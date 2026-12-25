/* hedy-gateway: entry point, event loop, CLI and self test. */
#include "gw.h"

#include <errno.h>
#include <getopt.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* ---- event loop ---- */
#define MAX_WATCH 40
static struct watch {
	int fd;
	short events;
	fd_cb cb;
	void *arg;
} watches[MAX_WATCH];
static int nwatch;
static volatile sig_atomic_t stopping;

void loop_add(int fd, short events, fd_cb cb, void *arg)
{
	if (nwatch == MAX_WATCH) {
		logm("fatal: too many descriptors");
		abort();
	}
	watches[nwatch++] = (struct watch){ fd, events, cb, arg };
}

void loop_mod(int fd, short events)
{
	for (int i = 0; i < nwatch; i++)
		if (watches[i].fd == fd)
			watches[i].events = events;
}

void loop_del(int fd)
{
	for (int i = 0; i < nwatch; i++)
		if (watches[i].fd == fd) {
			watches[i] = watches[--nwatch];
			return;
		}
}

static void on_signal(int sig)
{
	(void)sig;
	stopping = 1;
}

static uint32_t line_hash(void)
{
	bool reg;
	char number[64], access[64], buf[160];
	line_state_read(&reg, number, sizeof number, access, sizeof access);
	snprintf(buf, sizeof buf, "%d|%s|%s", reg, number, access);
	uint32_t h = 2166136261u;
	for (char *p = buf; *p; p++)
		h = (h ^ (uint8_t)*p) * 16777619u;
	return h;
}

/* Runtime status for UIs (LuCI): rewritten when it changes, checked every 5 s
 * and on exit. Lives in /tmp, not on flash. */
static void write_status(bool running, int64_t started)
{
	if (!cfg.status_file[0])
		return;
	static char last[2048];
	json_object *o = json_object_new_object();
	json_object_object_add(o, "version", json_object_new_string(HEDY_VERSION));
	json_object_object_add(o, "running", json_object_new_boolean(running));
	json_object_object_add(o, "pid", json_object_new_int(getpid()));
	json_object_object_add(o, "started", json_object_new_int64(started / 1000));
	json_object_object_add(o, "sip_registered", json_object_new_boolean(running && sip_registered()));
	json_object_object_add(o, "relay", json_object_new_string(cfg.relay));
	json_object_object_add(o, "relay_connected", json_object_new_boolean(running && relay_connected()));
	char th[128], tu[256], tp[256];
	int tport;
	bool turn = running && turn_credentials(th, sizeof th, &tport, tu, sizeof tu, tp, sizeof tp);
	memset(tp, 0, sizeof tp);
	json_object_object_add(o, "turn_ready", json_object_new_boolean(turn));
	if (running)
		json_object_object_add(o, "lines", lines_json());
	json_object_object_add(o, "in_call", json_object_new_boolean(running && media_last_app() != 0));
	json_object *online = json_object_new_array();
	for (int i = 0; running && i < MAX_DEVICES; i++)
		if (devices[i].used && control_device_online(&devices[i]))
			json_object_array_add(online, json_object_new_string(devices[i].id_hex));
	json_object_object_add(o, "online", online);
	bool reg;
	char number[64], access[64];
	line_state_read(&reg, number, sizeof number, access, sizeof access);
	json_object *line = json_object_new_object();
	json_object_object_add(line, "registered", json_object_new_boolean(reg));
	json_object_object_add(line, "number", json_object_new_string(number));
	json_object_object_add(line, "access", json_object_new_string(access));
	json_object_object_add(o, "line", line);
	const char *js = json_object_to_json_string_ext(o, JSON_C_TO_STRING_PLAIN);
	if (strcmp(js, last) != 0) {
		snprintf(last, sizeof last, "%s", js);
		write_file_atomic(cfg.status_file, js, strlen(js), 0644);
	}
	json_object_put(o);
}

static int run(void)
{
	signal(SIGPIPE, SIG_IGN);
	struct sigaction sa = { .sa_handler = on_signal };
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);
	if (state_init() < 0)
		return 1;
	int nd = devices_load();
	int nm = messages_load();
	lines_init();
	if (sip_init() < 0 || media_init() < 0 || control_init() < 0 || push_init() < 0 || relay_init() < 0 ||
	    turn_init() < 0)
		return 1;
	logm("hedy-gateway %s running: %d paired device(s), %d stored message(s)%s%s%s%s", HEDY_VERSION, nd, nm,
	     cfg.relay[0] ? ", relay " : "", cfg.relay, cfg.push[0] ? ", push " : "", cfg.push);
	struct timespec boot;
	clock_gettime(CLOCK_REALTIME, &boot);
	int64_t started = (int64_t)boot.tv_sec * 1000;
	write_status(true, started);
	int64_t next_line = now_ms() + 5000;
	uint32_t lh = line_hash();
	while (!stopping) {
		int64_t now = now_ms();
		int64_t d = now + 1000;
		int64_t s = sip_next_deadline(), m = media_next_deadline(), rl = relay_next_deadline(), tn = turn_next_deadline(), ln = lines_next_deadline();
		if (ln < d)
			d = ln;
		if (tn < d)
			d = tn;
		if (s < d)
			d = s;
		if (m < d)
			d = m;
		if (rl < d)
			d = rl;
		int timeout = d <= now ? 0 : (int)(d - now);
		struct pollfd pfd[MAX_WATCH];
		struct watch snap[MAX_WATCH];
		int n = nwatch;
		for (int i = 0; i < n; i++) {
			snap[i] = watches[i];
			pfd[i] = (struct pollfd){ .fd = watches[i].fd, .events = watches[i].events };
		}
		int r = poll(pfd, (nfds_t)n, timeout);
		if (r < 0 && errno != EINTR) {
			logm("poll: %s", strerror(errno));
			return 1;
		}
		for (int i = 0; r > 0 && i < n; i++) {
			if (!pfd[i].revents)
				continue;
			/* the watcher may have been removed by an earlier callback */
			bool alive = false;
			for (int j = 0; j < nwatch; j++)
				if (watches[j].fd == snap[i].fd && watches[j].arg == snap[i].arg)
					alive = true;
			if (alive)
				snap[i].cb(snap[i].fd, pfd[i].revents, snap[i].arg);
		}
		now = now_ms();
		media_tick(now);
		sip_tick(now);
		control_tick(now);
		relay_tick(now);
		turn_tick(now);
		lines_tick(now);
		if (now >= next_line) {
			next_line = now + 5000;
			uint32_t h = line_hash();
			if (h != lh) {
				lh = h;
				control_state_changed();
			}
			write_status(true, started);
		}
	}
	write_status(false, started);
	logm("stopping");
	return 0;
}

/* ---- self test ---- */

static void seq_bytes(uint8_t *b, size_t n, uint8_t start)
{
	for (size_t i = 0; i < n; i++)
		b[i] = (uint8_t)(start + i);
}

static void put_hex(json_object *o, const char *k, const uint8_t *b, size_t n)
{
	char h[2 * 600 + 1];
	hex_encode(b, n, h);
	json_object_object_add(o, k, json_object_new_string(h));
}

static json_object *vectors(void)
{
	json_object *o = json_object_new_object();
	uint8_t psk[32], device[16], ecp[32], esp[32], rc[16], rs[16], ecpub[32], espub[32];
	seq_bytes(psk, 32, 0x00);
	seq_bytes(device, 16, 0xa0);
	seq_bytes(ecp, 32, 0x40);
	seq_bytes(esp, 32, 0x60);
	seq_bytes(rc, 16, 0x80);
	seq_bytes(rs, 16, 0x90);
	x25519_public(ecp, ecpub);
	x25519_public(esp, espub);
	uint8_t ch[HELLO_LEN], sh[HELLO_LEN], shared[32], shared2[32];
	memcpy(ch, "HDY1", 4);
	ch[4] = 1;
	memcpy(ch + 5, device, 16);
	memcpy(ch + 21, ecpub, 32);
	memcpy(ch + 53, rc, 16);
	x25519_shared(esp, ecpub, shared);
	x25519_shared(ecp, espub, shared2);
	if (memcmp(shared, shared2, 32))
		fprintf(stderr, "x25519 mismatch\n");
	struct hs_keys k;
	hs_derive(psk, ch, espub, rs, shared, &k);
	memcpy(sh, "HDY1", 4);
	sh[4] = 2;
	memcpy(sh + 5, espub, 32);
	memcpy(sh + 37, rs, 16);
	memcpy(sh + 53, k.confirm, 16);
	json_object *hs = json_object_new_object();
	put_hex(hs, "psk", psk, 32);
	put_hex(hs, "device", device, 16);
	put_hex(hs, "eph_c_private", ecp, 32);
	put_hex(hs, "eph_s_private", esp, 32);
	put_hex(hs, "rand_c", rc, 16);
	put_hex(hs, "rand_s", rs, 16);
	put_hex(hs, "eph_c_public", ecpub, 32);
	put_hex(hs, "eph_s_public", espub, 32);
	put_hex(hs, "client_hello", ch, HELLO_LEN);
	put_hex(hs, "shared", shared, 32);
	put_hex(hs, "th", k.th, 32);
	put_hex(hs, "k_c2s", k.c2s, 32);
	put_hex(hs, "k_s2c", k.s2c, 32);
	put_hex(hs, "k_confirm", k.confirm_key, 32);
	put_hex(hs, "confirm", k.confirm, 16);
	put_hex(hs, "server_hello", sh, HELLO_LEN);
	json_object_object_add(o, "handshake", hs);

	json_object *frames = json_object_new_array();
	const char *pts[2] = { "{\"t\":\"ping\",\"n\":1}", "{\"t\":\"pong\",\"n\":1}" };
	for (int i = 0; i < 2; i++) {
		uint8_t nonce[12], ct[128];
		control_nonce(0, nonce);
		int cl = aead_seal(i ? k.s2c : k.c2s, nonce, NULL, 0, (const uint8_t *)pts[i], strlen(pts[i]), ct);
		json_object *f = json_object_new_object();
		json_object_object_add(f, "direction", json_object_new_string(i ? "s2c" : "c2s"));
		json_object_object_add(f, "counter", json_object_new_int(0));
		json_object_object_add(f, "plaintext", json_object_new_string(pts[i]));
		put_hex(f, "frame", ct, (size_t)cl);
		json_object_array_add(frames, f);
	}
	json_object_object_add(o, "control_frames", frames);

	json_object *media = json_object_new_array();
	uint8_t key[32];
	seq_bytes(key, 32, 0xc0);
	for (uint32_t dir = 0; dir < 2; dir++) {
		uint8_t pkt[9 + 8 + 16], nonce[12];
		uint8_t pt[8] = { 0x00, 0x00, 0x01, 0x40, 0x00, 0xf8, 0xff, 0xfe };
		uint32_t session = 0x12345678, seq = dir ? 7 : 1;
		pkt[0] = 1;
		pkt[1] = 0x12; pkt[2] = 0x34; pkt[3] = 0x56; pkt[4] = 0x78;
		pkt[5] = 0; pkt[6] = 0; pkt[7] = 0; pkt[8] = (uint8_t)seq;
		media_nonce(dir, seq, nonce);
		aead_seal(key, nonce, pkt, 9, pt, sizeof pt, pkt + 9);
		json_object *m = json_object_new_object();
		put_hex(m, "key", key, 32);
		json_object_object_add(m, "direction", json_object_new_int((int)dir));
		json_object_object_add(m, "type", json_object_new_int(1));
		json_object_object_add(m, "session", json_object_new_int64(session));
		json_object_object_add(m, "seq", json_object_new_int64(seq));
		put_hex(m, "plaintext", pt, sizeof pt);
		put_hex(m, "packet", pkt, sizeof pkt);
		json_object_array_add(media, m);
	}
	json_object_object_add(o, "media_packets", media);

	/* §7 push box */
	uint8_t prk[32], kp[32], nonce[12], box[12 + 128];
	hkdf_extract((const uint8_t *)"hedy push", 9, psk, 32, prk);
	hkdf_expand(prk, (const uint8_t *)"hedy v1 push", 12, kp, 32);
	seq_bytes(nonce, 12, 0xb0);
	const char *pj = "{\"t\":\"call\",\"id\":\"C0FFEE00-0000-4000-8000-000000000001\",\"from\":\"+810000000000\",\"time\":1}";
	memcpy(box, nonce, 12);
	int bl = aead_seal(kp, nonce, device, 16, (const uint8_t *)pj, strlen(pj), box + 12);
	json_object *p = json_object_new_object();
	put_hex(p, "k_push", kp, 32);
	put_hex(p, "nonce", nonce, 12);
	json_object_object_add(p, "plaintext", json_object_new_string(pj));
	put_hex(p, "box", box, 12 + (size_t)bl);
	json_object_object_add(o, "push", p);
	return o;
}

static int selftest(const char *vec_path, const char *write_path)
{
	int bad = 0;
	/* base64url */
	uint8_t b[40] = { 0 }, d[40];
	char e[80];
	for (size_t n = 0; n < 40; n++) {
		seq_bytes(b, n, (uint8_t)(n * 7));
		b64url_encode(b, n, e);
		if (b64url_decode(e, d, sizeof d) != (int)n || memcmp(b, d, n)) {
			fprintf(stderr, "b64 failed at %zu\n", n);
			bad++;
		}
	}
	/* RFC 2617 §3.5 example (GET /dir/index.html) */
	char resp[33];
	sip_digest_response("Mufasa", "testrealm@host.com", "Circle Of Life", "GET", "/dir/index.html",
	                    "dcd98b7102dd2f0e8b11d0f600bfb0c093", "auth", "00000001", "0a4f113b", resp);
	if (strcmp(resp, "6629fae49393a05397450978507c4ef1")) {
		fprintf(stderr, "digest: %s\n", resp);
		bad++;
	}
	/* SIP parsing */
	char msg[] = "INVITE sip:hedy@10.0.0.2:5070 SIP/2.0\r\n"
	             "v: SIP/2.0/UDP 10.0.0.1:5060;rport;branch=z9hG4bKabc\r\n"
	             "Via: SIP/2.0/UDP 10.0.0.9;branch=z9hG4bKdef\r\n"
	             "f: \"Alice \\\"A\\\"\" <sip:+81312345678@10.0.0.1>;tag=xyz\r\n"
	             "To: <sip:hedy@10.0.0.2>\r\n"
	             "i: 1@x\r\nCSeq: 7 INVITE\r\nl: 4\r\n\r\nabcdEXTRA";
	struct sipmsg m;
	char v[64];
	if (sip_parse(msg, strlen(msg), &m) < 0 || !m.request || strcmp(m.method, "INVITE") || m.body_len != 4 ||
	    strcmp(m.body, "abcd") || !sip_hdr(&m, "Call-ID") || strcmp(sip_hdr(&m, "Call-ID"), "1@x") ||
	    sip_param(sip_hdr(&m, "Via"), "branch", v, sizeof v) < 0 || strcmp(v, "z9hG4bKabc") ||
	    sip_param(sip_hdr(&m, "From"), "tag", v, sizeof v) < 0 || strcmp(v, "xyz")) {
		fprintf(stderr, "sip parse failed\n");
		bad++;
	}
	char auth[] = "Digest realm=\"asterisk\",nonce=\"1/abc\", qop=\"auth\",algorithm=MD5";
	if (sip_param(auth, "nonce", v, sizeof v) < 0 || strcmp(v, "1/abc") || sip_param(auth, "qop", v, sizeof v) < 0 ||
	    strcmp(v, "auth")) {
		fprintf(stderr, "auth param parse failed\n");
		bad++;
	}
	bad += media_selftest();
	/* AEAD tamper */
	uint8_t key[32] = { 1 }, nonce[12] = { 2 }, ct[64], pt[64];
	int cl = aead_seal(key, nonce, (const uint8_t *)"a", 1, (const uint8_t *)"hello", 5, ct);
	ct[0] ^= 1;
	if (cl != 21 || aead_open(key, nonce, (const uint8_t *)"a", 1, ct, (size_t)cl, pt) >= 0) {
		fprintf(stderr, "aead tamper not detected\n");
		bad++;
	}
	/* vectors */
	json_object *vec = vectors();
	const char *js = json_object_to_json_string_ext(vec, JSON_C_TO_STRING_PRETTY | JSON_C_TO_STRING_NOSLASHESCAPE);
	if (write_path) {
		FILE *f = fopen(write_path, "w");
		if (!f) {
			perror(write_path);
			bad++;
		} else {
			fprintf(f, "%s\n", js);
			fclose(f);
		}
	}
	if (vec_path) {
		json_object *ref = json_object_from_file(vec_path);
		if (!ref || !json_object_equal(ref, vec)) {
			fprintf(stderr, "vectors differ from %s\n", vec_path);
			bad++;
		}
		json_object_put(ref);
	}
	json_object_put(vec);
	printf("selftest: %s (%d failure%s)\n", bad ? "FAILED" : "ok", bad, bad == 1 ? "" : "s");
	return bad ? 1 : 0;
}

/* ---- CLI ---- */

static void usage(void)
{
	fprintf(stderr,
	        "usage: hedy-gateway run -c CONFIG [-v]\n"
	        "       hedy-gateway pair -c CONFIG --name DEVICE-NAME [--json] [--pending]\n"
	        "       hedy-gateway devices -c CONFIG [--json]\n"
	        "       hedy-gateway revoke -c CONFIG DEVICE-ID\n"
	        "       hedy-gateway rename -c CONFIG DEVICE-ID NAME\n"
	        "       hedy-gateway check -c CONFIG [--json]\n"
	        "       hedy-gateway push-test -c CONFIG DEVICE-ID [--voip]\n"
	        "       hedy-gateway selftest [--vectors FILE] [--write-vectors FILE]\n");
}

/* Prefer explicitly configured direct addresses, followed by the automatic address. */
static void default_direct(void)
{
	if (cfg.direct_explicit || cfg.ndirect >= MAX_DIRECT)
		return;
	char a[sizeof cfg.direct[0]];
	auto_direct(a, sizeof a);
	if (!a[0])
		return;
	for (int i = 0; i < cfg.ndirect; i++)
		if (!strcmp(cfg.direct[i], a))
			return;
	snprintf(cfg.direct[cfg.ndirect], sizeof cfg.direct[0], "%s", a);
	cfg.ndirect++;
}

int main(int argc, char **argv)
{
	if (argc < 2) {
		usage();
		return 2;
	}
	const char *cmd = argv[1];
	const char *conf = NULL, *name = NULL, *vec = NULL, *wvec = NULL;
	int verbose = 0;
	bool voip = false, as_json = false, pending = false;
	static struct option opts[] = { { "config", required_argument, 0, 'c' },
		                        { "name", required_argument, 0, 'n' },
		                        { "vectors", required_argument, 0, 'V' },
		                        { "write-vectors", required_argument, 0, 'W' },
		                        { "verbose", no_argument, 0, 'v' },
		                        { "voip", no_argument, 0, 'P' },
		                        { "pending", no_argument, 0, 'T' },
		                        { "json", no_argument, 0, 'J' },
		                        { 0, 0, 0, 0 } };
	optind = 2;
	int c;
	while ((c = getopt_long(argc, argv, "c:n:v", opts, NULL)) != -1) {
		switch (c) {
		case 'c': conf = optarg; break;
		case 'n': name = optarg; break;
		case 'V': vec = optarg; break;
		case 'W': wvec = optarg; break;
		case 'v': verbose++; break;
		case 'P': voip = true; break;
		case 'T': pending = true; break;
		case 'J': as_json = true; break;
		default: usage(); return 2;
		}
	}
	config_defaults();
	if (!strcmp(cmd, "selftest"))
		return selftest(vec, wvec);
	if (!conf) {
		usage();
		return 2;
	}
	if (!strcmp(cmd, "check"))
		return config_check(conf, as_json);
	if (config_load(conf) < 0)
		return 1;
	if (verbose > cfg.verbose)
		cfg.verbose = verbose;
	if (!strcmp(cmd, "run"))
		return run();
	if (state_init() < 0)
		return 1;
	devices_load();
	if (!strcmp(cmd, "pair")) {
		if (!name) {
			usage();
			return 2;
		}
		default_direct();
		/* The app needs a way in: a direct address or the relay. */
		if (!cfg.ndirect && !cfg.relay[0]) {
			fprintf(stderr, "no address for the app: set direct= or relay=\n");
			return 1;
		}
		struct device *d = device_create(name, pending);
		if (!d) {
			fprintf(stderr, "cannot create device record\n");
			return 1;
		}
		char *uri = pair_uri(d);
		if (as_json) {
			json_object *o = json_object_new_object();
			json_object_object_add(o, "id", json_object_new_string(d->id_hex));
			json_object_object_add(o, "name", json_object_new_string(d->name));
			json_object_object_add(o, "uri", json_object_new_string(uri));
			printf("%s\n", json_object_to_json_string_ext(o, JSON_C_TO_STRING_PLAIN));
			json_object_put(o);
		} else {
			printf("%s\n", uri);
			fprintf(stderr, "paired device %s (%s); show the URI as a QR code once, then clear it.\n", d->id_hex, d->name);
		}
		memset(uri, 0, strlen(uri));
		free(uri);
		return 0;
	}
	if (!strcmp(cmd, "devices")) {
		if (as_json) {
			json_object *a = json_object_new_array();
			for (int i = 0; i < MAX_DEVICES; i++)
				if (devices[i].used) {
					json_object *o = json_object_new_object();
					json_object_object_add(o, "id", json_object_new_string(devices[i].id_hex));
					json_object_object_add(o, "name", json_object_new_string(devices[i].name));
					json_object_object_add(o, "created", json_object_new_int64(devices[i].created));
					json_object_object_add(o, "push", json_object_new_boolean(devices[i].push_voip[0] != 0));
					json_object_array_add(a, o);
				}
			printf("%s\n", json_object_to_json_string_ext(a, JSON_C_TO_STRING_PLAIN));
			json_object_put(a);
			return 0;
		}
		for (int i = 0; i < MAX_DEVICES; i++)
			if (devices[i].used) {
				char t[32];
				time_t ct = (time_t)devices[i].created;
				struct tm tm;
				localtime_r(&ct, &tm);
				strftime(t, sizeof t, "%Y-%m-%d %H:%M", &tm);
				printf("%s  %-24s  paired %s  push %s\n", devices[i].id_hex, devices[i].name, t,
				       devices[i].push_voip[0] ? "yes" : "no");
			}
		return 0;
	}
	if (!strcmp(cmd, "push-test")) {
		struct device *d = optind < argc ? device_find_hex(argv[optind]) : NULL;
		if (!d) {
			fprintf(stderr, "no such device\n");
			return 1;
		}
		if (push_init() < 0)
			return 1;
		return push_test(d, voip);
	}
	if (!strcmp(cmd, "rename")) {
		if (optind + 1 >= argc || strlen(argv[optind + 1]) >= sizeof devices[0].name) {
			usage();
			return 2;
		}
		if (device_rename(argv[optind], argv[optind + 1]) < 0) {
			fprintf(stderr, "no such device %s\n", argv[optind]);
			return 1;
		}
		printf("renamed %s\n", argv[optind]);
		return 0;
	}
	if (!strcmp(cmd, "revoke")) {
		if (optind >= argc) {
			usage();
			return 2;
		}
		if (device_revoke(argv[optind]) < 0) {
			fprintf(stderr, "no such device %s\n", argv[optind]);
			return 1;
		}
		printf("revoked %s\n", argv[optind]);
		return 0;
	}
	usage();
	return 2;
}
