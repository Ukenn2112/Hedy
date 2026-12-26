/* hedy-gateway: TURN relay for call media (protocol §5; RFC 8656 subset over UDP).
 *
 * Outside the home network the app cannot reach the media port directly. Each
 * side then holds a TURN allocation on the relay provider; they exchange relayed
 * addresses over the control channel (`relay.candidate`) and bind a channel to
 * the peer's. Media packets travel unchanged (still end-to-end encrypted) as
 * ChannelData.
 *
 * A device with several lines (lines.c) gets two allocations for a call, over the
 * two best, and every packet goes out on both: the far end drops the second copy
 * (replay window), so losing a line is not heard. A lost one is opened again, on
 * another line if there is one that works.
 *
 * Credentials come from the relay service (`POST /v1/turn/<gw>`) and are fetched
 * by a background thread well before they expire, so a call never waits on HTTPS.
 * Everything else runs on the event loop.
 */
#include "gw.h"

#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/ssl.h>

#define STUN_MAGIC 0x2112A442u
#define CHANNEL 0x4000 /* the first; every address of the app has its own */
#define MAX_PEERS 512
#define LIFETIME_S 600
#define REFRESH_MS 240000
#define CRED_TTL_S 86400
#define CRED_RENEW_S 7200
/* An Allocate unanswered this long starts over on a new socket (a new source
 * port, so a new NAT mapping and path). */
#define ALLOC_RETRY_MS 2000
#define ALLOC_SOCKETS 3      /* at once; then one every RETRY_MS while the call lasts */
#define RETRY_MS 5000
/* A STUN Binding goes to the server this often: a line that is gone does not say so. */
#define CHECK_MS 1000
#define CHECKS 8         /* answers may come this many checks late */
#define DEAD_MS 2500      /* nothing at all comes in */
#define DEAD_LAST_MS 6000 /* the only one that works may be slow: not given up for a stall */
#define DEAF_MS 4500      /* sound comes in, but no answer: the way out is dead */
#define DEAF_LAST_MS 8000
#define BIND_TRIES 4
#define SLOW_MS 150       /* a check takes this much longer than the quickest one: packets queue up */

enum { A_USERNAME = 0x0006, A_MI = 0x0008, A_ERROR = 0x0009, A_CHANNEL = 0x000C, A_LIFETIME = 0x000D,
       A_PEER = 0x0012, A_REALM = 0x0014, A_NONCE = 0x0015, A_RELAYED = 0x0016, A_TRANSPORT = 0x0019,
       A_MAPPED = 0x0020 };
enum { M_BINDING = 0x0001, M_ALLOCATE = 0x0003, M_REFRESH = 0x0004, M_CHANNEL_BIND = 0x0009 };

/* ---- credentials (background thread) ---- */

static struct {
	pthread_mutex_t mu;
	bool have;
	char host[128];
	int port;
	char user[256];
	char pass[256];
	time_t expires;
	struct sockaddr_in addr;
} C = { .mu = PTHREAD_MUTEX_INITIALIZER };

static struct url relay_url;

/* Picks the first `turn:host:port?transport=udp` URL of the entry with credentials. */
static bool parse_ice(const char *body, char *host, size_t hl, int *port, char *user, size_t ul, char *pass, size_t pl)
{
	json_object *root = json_tokener_parse(body), *servers, *v;
	bool ok = false;
	if (!root)
		return false;
	if (json_object_object_get_ex(root, "iceServers", &servers) && json_object_is_type(servers, json_type_array)) {
		for (size_t i = 0; !ok && i < json_object_array_length(servers); i++) {
			json_object *s = json_object_array_get_idx(servers, i), *urls, *u, *p;
			if (!json_object_object_get_ex(s, "username", &u) || !json_object_object_get_ex(s, "credential", &p) ||
			    !json_object_object_get_ex(s, "urls", &urls))
				continue;
			size_t n = json_object_is_type(urls, json_type_array) ? json_object_array_length(urls) : 1;
			for (size_t j = 0; !ok && j < n; j++) {
				v = json_object_is_type(urls, json_type_array) ? json_object_array_get_idx(urls, j) : urls;
				const char *url = json_object_get_string(v);
				if (!url || strncmp(url, "turn:", 5) || !strstr(url, "transport=udp"))
					continue;
				char hp[160];
				size_t l = strcspn(url + 5, "?");
				if (l >= sizeof hp)
					continue;
				memcpy(hp, url + 5, l);
				hp[l] = 0;
				if (parse_hostport(hp, host, hl, port, 3478) < 0)
					continue;
				snprintf(user, ul, "%s", json_object_get_string(u));
				snprintf(pass, pl, "%s", json_object_get_string(p));
				ok = true;
			}
		}
	}
	json_object_put(root);
	return ok;
}

static bool fetch_credentials(void)
{
	int fd = -1;
	int line;
	SSL *ssl = tls_open(relay_url.host, relay_url.port, 10000, &fd, &line);
	if (!ssl)
		return false;
	char gw[32], head[640];
	b64url_encode(gateway_id, 16, gw);
	int hl = snprintf(head, sizeof head,
	                  "POST %s/v1/turn/%s?ttl=%d HTTP/1.1\r\nHost: %s\r\nAuthorization: Bearer %s\r\n"
	                  "Content-Length: 0\r\nConnection: close\r\nUser-Agent: hedy-gateway/%s\r\n\r\n",
	                  relay_url.path, gw, CRED_TTL_S, relay_url.host, relay_token(), HEDY_VERSION);
	bool ok = false;
	char *buf = malloc(16384);
	size_t n = 0;
	if (buf && tls_write_all(ssl, head, (size_t)hl) == 0) {
		int r;
		while (n < 16383 && (r = SSL_read(ssl, buf + n, (int)(16383 - n))) > 0)
			n += (size_t)r;
		buf[n] = 0;
		char *body = strstr(buf, "\r\n\r\n");
		if (body && !strncmp(buf, "HTTP/1.1 20", 11)) {
			char host[128], user[256], pass[256];
			int port;
			if (parse_ice(body + 4, host, sizeof host, &port, user, sizeof user, pass, sizeof pass)) {
				struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port) };
				if (line_resolve4(host, &a.sin_addr) == 0) {
					pthread_mutex_lock(&C.mu);
					snprintf(C.host, sizeof C.host, "%s", host);
					C.port = port;
					snprintf(C.user, sizeof C.user, "%s", user);
					snprintf(C.pass, sizeof C.pass, "%s", pass);
					C.addr = a;
					C.expires = time(NULL) + CRED_TTL_S;
					C.have = true;
					pthread_mutex_unlock(&C.mu);
					lines_target(&a);
					ok = true;
				}
			}
			memset(pass, 0, sizeof pass);
		} else if (n) {
			logm("turn: credentials request failed: %.40s", buf);
		}
	}
	if (buf) {
		memset(buf, 0, n);
		free(buf);
	}
	tls_close(ssl, fd);
	return ok;
}

static void *cred_thread(void *arg)
{
	(void)arg;
	bool logged = false;
	unsigned backoff = 5; /* at boot the uplink is often not up yet */
	for (;;) {
		pthread_mutex_lock(&C.mu);
		bool need = !C.have || C.expires - time(NULL) < CRED_RENEW_S;
		pthread_mutex_unlock(&C.mu);
		if (need) {
			if (fetch_credentials()) {
				if (!logged)
					logm("turn: relay credentials ready (%s:%d)", C.host, C.port);
				logged = true;
				backoff = 5;
			} else {
				sleep(backoff);
				backoff = backoff * 2 > 300 ? 300 : backoff * 2;
				continue;
			}
		}
		sleep(300);
	}
	return NULL;
}

/* ---- per-call allocations (event loop) ---- */

#define LEGS 2

struct leg {
	int fd;             /* -1: closed, opened again at retry_at */
	int line;
	bool ready;         /* allocated */
	char realm[128], nonce[256];
	uint8_t key[16];
	struct sockaddr_in relayed, mapped;
	uint16_t channel;   /* bound to the peer's present or previous address; 0: none */
	uint16_t want;      /* the one for the present address */
	bool bind_wanted, refresh_wanted;
	/* the one outstanding request */
	bool pending;
	uint16_t req_type;
	uint8_t tid[12];
	int tries;
	int auth_retries;
	int64_t next_tx;
	int64_t next_refresh;
	int64_t alloc_since; /* when the Allocate began to wait for an answer */
	int64_t retry_at;
	int sockets;         /* opened in a row without an allocation */
	int64_t last_rx, next_check;
	struct { uint8_t tid[12]; int64_t at; } check[CHECKS]; /* at 0: answered */
	unsigned checks;
	int64_t answered;    /* when the last answer came */
	int64_t answered_at; /* and when that check had been sent */
	int rtt, best_rtt;
	int refusals;        /* of the channel, in a row; the next try is at bind_at */
	int64_t bind_at;
};

static struct {
	bool on;
	char user[256];
	struct sockaddr_in srv;
	struct sockaddr_in peer;
	bool have_peer;
	struct sockaddr_in peers[MAX_PEERS]; /* all that the app has had in this call */
	int npeers;
	uint16_t channel;    /* that of the present one */
	int64_t started;
	int first;           /* the leg whose address the app got as the first */
	char said[LEGS][64]; /* the candidates as last announced */
	struct leg leg[LEGS];
} T = { .leg = { { .fd = -1 }, { .fd = -1 } } };

static const char *leg_name(const struct leg *l)
{
	static char name[64];
	line_name(l->line, name, sizeof name);
	return name;
}

static struct leg *other(const struct leg *l)
{
	return &T.leg[l == &T.leg[0]];
}

/* The best line that the other leg does not hold; -1: none is left. */
static int leg_line(const struct leg *l)
{
	int order[MAX_LINES], n = lines_pick(order);
	const struct leg *o = other(l);
	for (int i = 0; i < n; i++)
		if (o->fd < 0 || o->line != order[i])
			return order[i];
	return -1;
}

static uint8_t *put16(uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t)(v >> 8);
	p[1] = (uint8_t)v;
	return p + 2;
}

static uint8_t *put_attr(uint8_t *p, uint16_t type, const void *v, size_t len)
{
	p = put16(p, type);
	p = put16(p, (uint16_t)len);
	memcpy(p, v, len);
	size_t pad = (4 - len % 4) % 4;
	memset(p + len, 0, pad);
	return p + len + pad;
}

static void xor_addr(const struct sockaddr_in *a, uint8_t out[8])
{
	uint32_t ip = ntohl(a->sin_addr.s_addr) ^ STUN_MAGIC;
	uint16_t port = ntohs(a->sin_port) ^ (uint16_t)(STUN_MAGIC >> 16);
	out[0] = 0;
	out[1] = 1;
	put16(out + 2, port);
	out[4] = (uint8_t)(ip >> 24);
	out[5] = (uint8_t)(ip >> 16);
	out[6] = (uint8_t)(ip >> 8);
	out[7] = (uint8_t)ip;
}

static bool parse_xor_addr(const uint8_t *v, size_t len, struct sockaddr_in *a)
{
	if (len < 8 || v[1] != 1)
		return false;
	memset(a, 0, sizeof *a);
	a->sin_family = AF_INET;
	a->sin_port = htons((uint16_t)(((v[2] << 8) | v[3]) ^ (STUN_MAGIC >> 16)));
	uint32_t ip = ((uint32_t)v[4] << 24 | (uint32_t)v[5] << 16 | (uint32_t)v[6] << 8 | v[7]) ^ STUN_MAGIC;
	a->sin_addr.s_addr = htonl(ip);
	return true;
}

static void put_header(uint8_t *pkt, uint16_t type, size_t len, const uint8_t tid[12])
{
	put16(pkt, type);
	put16(pkt + 2, (uint16_t)len);
	pkt[4] = STUN_MAGIC >> 24;
	pkt[5] = (STUN_MAGIC >> 16) & 0xff;
	pkt[6] = (STUN_MAGIC >> 8) & 0xff;
	pkt[7] = STUN_MAGIC & 0xff;
	memcpy(pkt + 8, tid, 12);
}

static void leg_tx(struct leg *l, const uint8_t *pkt, size_t n)
{
	sendto(l->fd, pkt, n, 0, (struct sockaddr *)&T.srv, sizeof T.srv);
}

static void send_request(struct leg *l, uint16_t type, bool fresh)
{
	uint8_t pkt[800], *p = pkt + 20, v[8];
	if (type == M_ALLOCATE) {
		static const uint8_t udp[4] = { 17, 0, 0, 0 };
		p = put_attr(p, A_TRANSPORT, udp, 4);
	}
	if (type == M_ALLOCATE || type == M_REFRESH) {
		uint8_t lt[4] = { 0, 0, (uint8_t)(LIFETIME_S >> 8), (uint8_t)LIFETIME_S };
		if (!T.on)
			memset(lt, 0, 4); /* deallocate */
		p = put_attr(p, A_LIFETIME, lt, 4);
	}
	if (type == M_CHANNEL_BIND) {
		uint8_t ch[4] = { (uint8_t)(l->want >> 8), (uint8_t)l->want, 0, 0 };
		p = put_attr(p, A_CHANNEL, ch, 4);
		xor_addr(&T.peer, v);
		p = put_attr(p, A_PEER, v, 8);
	}
	if (fresh)
		random_bytes(l->tid, 12);
	if (l->nonce[0]) {
		p = put_attr(p, A_USERNAME, T.user, strlen(T.user));
		p = put_attr(p, A_REALM, l->realm, strlen(l->realm));
		p = put_attr(p, A_NONCE, l->nonce, strlen(l->nonce));
		/* MESSAGE-INTEGRITY covers the header with the length including itself */
		put_header(pkt, type, (size_t)(p - pkt) - 20 + 24, l->tid);
		uint8_t mac[20];
		unsigned ml = 0;
		HMAC(EVP_sha1(), l->key, 16, pkt, (size_t)(p - pkt), mac, &ml);
		p = put_attr(p, A_MI, mac, 20);
	}
	put_header(pkt, type, (size_t)(p - pkt) - 20, l->tid);
	leg_tx(l, pkt, (size_t)(p - pkt));
	l->pending = true;
	l->req_type = type;
	l->tries++;
	l->next_tx = now_ms() + (500 << (l->tries > 4 ? 4 : l->tries - 1));
}

static void start_request(struct leg *l, uint16_t type)
{
	l->tries = 0;
	send_request(l, type, true);
}

static void next_request(struct leg *l)
{
	if (l->pending || !l->ready)
		return;
	if (l->refresh_wanted) {
		l->refresh_wanted = false;
		start_request(l, M_REFRESH);
	} else if (T.have_peer && now_ms() >= l->bind_at && (l->bind_wanted || l->channel != l->want)) {
		l->bind_wanted = false;
		start_request(l, M_CHANNEL_BIND);
	}
}

/* The address the app is to send to as its first (0) and its second (1). An app
 * that knows only the first must always have one there that works. */
static const struct leg *candidate(int which)
{
	if (!T.on)
		return NULL;
	const struct leg *a = &T.leg[T.first], *b = other(a);
	if (!a->ready && b->ready && (T.said[0][0] || now_ms() - T.started >= ALLOC_RETRY_MS)) {
		T.first = !T.first;
		a = b;
		b = other(a);
	}
	const struct leg *l = which ? b : a;
	return l->ready ? l : NULL;
}

json_object *turn_candidate_msg(int which)
{
	const struct leg *l = candidate(which);
	if (!l || call.state == CALL_IDLE)
		return NULL;
	char s[64];
	addr_str((const struct sockaddr *)&l->relayed, s, sizeof s);
	json_object *o = json_object_new_object();
	json_object_object_add(o, "t", json_object_new_string(!which ? "relay.candidate" : "relay.standby"));
	json_object_object_add(o, "id", json_object_new_string(call.id));
	json_object_object_add(o, "addr", json_object_new_string(s));
	return o;
}

static void announce(void)
{
	for (int i = 0; i < LEGS; i++) {
		const struct leg *l = candidate(i);
		char s[64] = "";
		if (l)
			addr_str((const struct sockaddr *)&l->relayed, s, sizeof s);
		if (!l || !strcmp(s, T.said[i]))
			continue;
		json_object *o = turn_candidate_msg(i);
		if (!o)
			continue;
		snprintf(T.said[i], sizeof T.said[i], "%s", s);
		control_broadcast(o, true);
	}
}

static void on_turn(int fd, short rev, void *arg);

static void leg_close(struct leg *l, int64_t retry_at)
{
	if (l->fd >= 0) {
		loop_del(l->fd);
		close(l->fd);
	}
	int sockets = l->sockets;
	memset(l, 0, sizeof *l);
	l->fd = -1;
	l->sockets = sockets;
	l->retry_at = retry_at;
}

/* A new socket with a fresh Allocate on it. */
static void leg_open(struct leg *l)
{
	int64_t now = now_ms();
	leg_close(l, now + RETRY_MS);
	int line = leg_line(l);
	if (line < 0)
		return;
	l->sockets++;
	int fd = socket(AF_INET, SOCK_DGRAM, 0);
	if (fd < 0 || line_bind(line, fd) < 0) {
		if (fd >= 0)
			close(fd);
		return;
	}
	l->fd = fd;
	l->line = line;
	l->want = T.channel;
	mark_voice(fd);
	set_nonblock(fd);
	loop_add(fd, POLLIN, on_turn, l);
	l->alloc_since = l->last_rx = now;
	start_request(l, M_ALLOCATE);
}

/* The line of a working allocation is gone, or the allocation is. */
static void leg_lost(struct leg *l, const char *why)
{
	logm("turn: %s: %s; opening it again", leg_name(l), why);
	line_failed(l->line);
	relay_check(l->line);
	l->sockets = 0;
	leg_open(l);
	announce();
}

static void on_response(struct leg *l, const uint8_t *pkt, size_t n)
{
	if (n < 20)
		return;
	uint16_t type = (uint16_t)(pkt[0] << 8 | pkt[1]);
	uint16_t method = type & 0x3EEF, cls = type & 0x0110;
	bool check = false;
	int64_t sent = 0;
	for (int i = 0; method == M_BINDING && i < CHECKS; i++)
		if (l->check[i].at && !memcmp(pkt + 8, l->check[i].tid, 12)) {
			check = true;
			sent = l->check[i].at;
			l->check[i].at = 0;
		}
	if (!check && (!l->pending || memcmp(pkt + 8, l->tid, 12) || method != l->req_type))
		return;
	const uint8_t *realm = NULL, *nonce = NULL, *relayed = NULL, *mapped = NULL;
	size_t realm_l = 0, nonce_l = 0, relayed_l = 0, mapped_l = 0;
	int code = 0;
	for (size_t i = 20; i + 4 <= n;) {
		uint16_t at = (uint16_t)(pkt[i] << 8 | pkt[i + 1]), al = (uint16_t)(pkt[i + 2] << 8 | pkt[i + 3]);
		if (i + 4 + al > n)
			break;
		const uint8_t *v = pkt + i + 4;
		if (at == A_REALM)
			realm = v, realm_l = al;
		else if (at == A_NONCE)
			nonce = v, nonce_l = al;
		else if (at == A_RELAYED)
			relayed = v, relayed_l = al;
		else if (at == A_MAPPED)
			mapped = v, mapped_l = al;
		else if (at == A_ERROR && al >= 4)
			code = v[2] * 100 + v[3];
		i += 4 + al + ((4 - al % 4) % 4);
	}
	if (check) {
		/* The allocation belongs to the address we had; after a redial of the line it is void. */
		struct sockaddr_in m;
		l->answered = now_ms();
		if (sent >= l->answered_at) {
			l->answered_at = sent;
			l->rtt = (int)(l->answered - sent);
			if (!l->best_rtt || l->rtt < l->best_rtt)
				l->best_rtt = l->rtt ? l->rtt : 1;
		}
		if (cls == 0x0100 && l->ready && mapped && parse_xor_addr(mapped, mapped_l, &m)) {
			if (l->mapped.sin_port && (m.sin_addr.s_addr != l->mapped.sin_addr.s_addr || m.sin_port != l->mapped.sin_port))
				leg_lost(l, "our address has changed");
			else
				l->mapped = m;
		}
		return;
	}
	l->pending = false;
	l->alloc_since = now_ms(); /* the server answers: give the next step its own time */
	if (cls == 0x0100)
		l->auth_retries = 0;
	if (cls == 0x0110) {
		if ((code == 401 || code == 438) && nonce && nonce_l < sizeof l->nonce && l->auth_retries++ < 3) {
			if (realm && realm_l < sizeof l->realm) {
				memcpy(l->realm, realm, realm_l);
				l->realm[realm_l] = 0;
			}
			memcpy(l->nonce, nonce, nonce_l);
			l->nonce[nonce_l] = 0;
			char pass[256];
			pthread_mutex_lock(&C.mu);
			snprintf(pass, sizeof pass, "%s", C.pass);
			pthread_mutex_unlock(&C.mu);
			char k[700];
			int kl = snprintf(k, sizeof k, "%s:%s:%s", T.user, l->realm, pass);
			unsigned dl = 0;
			EVP_Digest(k, (size_t)kl, l->key, &dl, EVP_md5(), NULL);
			memset(k, 0, sizeof k);
			memset(pass, 0, sizeof pass);
			start_request(l, method);
			return;
		}
		logm("turn: %s: request 0x%03x failed (%d)", leg_name(l), method, code);
		if (method == M_CHANNEL_BIND && code != 437 && ++l->refusals < BIND_TRIES) { /* the allocation itself is fine */
			l->bind_at = now_ms() + 1000 * l->refusals;
			l->bind_wanted = true;
			next_request(l);
			return;
		}
		leg_close(l, now_ms() + RETRY_MS * (l->sockets < 6 ? l->sockets + 1 : 6));
		announce();
		return;
	}
	if (cls != 0x0100)
		return;
	if (method == M_ALLOCATE && relayed && parse_xor_addr(relayed, relayed_l, &l->relayed)) {
		l->ready = true;
		l->sockets = 0;
		l->next_refresh = now_ms() + REFRESH_MS;
		l->next_check = now_ms() + CHECK_MS;
		l->answered = now_ms();
		if (mapped)
			parse_xor_addr(mapped, mapped_l, &l->mapped);
		char s[64];
		addr_str((struct sockaddr *)&l->relayed, s, sizeof s);
		logm("turn: %s: relayed address %s", leg_name(l), s);
		announce();
	} else if (method == M_CHANNEL_BIND) {
		if (l->channel != l->want) {
			char s[64];
			addr_str((struct sockaddr *)&T.peer, s, sizeof s);
			logm("turn: %s: channel bound to the app's relay %s", leg_name(l), s);
		}
		l->channel = l->want;
		l->refusals = 0;
	}
	next_request(l);
}

static void on_turn(int fd, short rev, void *arg)
{
	(void)rev;
	struct leg *l = arg;
	for (int burst = 0; burst < 32 && l->fd == fd; burst++) {
		uint8_t pkt[1600];
		struct sockaddr_in from;
		socklen_t fl = sizeof from;
		ssize_t n = recvfrom(fd, pkt, sizeof pkt, 0, (struct sockaddr *)&from, &fl);
		if (n < 4)
			return;
		if (from.sin_addr.s_addr != T.srv.sin_addr.s_addr || from.sin_port != T.srv.sin_port)
			continue;
		l->last_rx = now_ms();
		if (pkt[0] >= 0x40 && pkt[0] <= 0x4F) {
			size_t len = (size_t)(pkt[2] << 8 | pkt[3]);
			if (4 + len <= (size_t)n)
				media_from_turn(pkt + 4, len);
		} else if (pkt[0] < 2) {
			on_response(l, pkt, (size_t)n);
		}
	}
}

int turn_init(void)
{
	if (!cfg.relay[0])
		return 0;
	if (url_parse(cfg.relay, &relay_url) < 0)
		return -1;
	pthread_t t;
	pthread_attr_t a;
	pthread_attr_init(&a);
	pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
	pthread_attr_setstacksize(&a, 256 * 1024);
	int rc = pthread_create(&t, &a, cred_thread, NULL);
	pthread_attr_destroy(&a);
	return rc ? -1 : 0;
}

bool turn_credentials(char *host, size_t hl, int *port, char *user, size_t ul, char *pass, size_t pl)
{
	pthread_mutex_lock(&C.mu);
	bool ok = C.have && C.expires > time(NULL) + 600;
	if (ok) {
		snprintf(host, hl, "%s", C.host);
		*port = C.port;
		snprintf(user, ul, "%s", C.user);
		snprintf(pass, pl, "%s", C.pass);
	}
	pthread_mutex_unlock(&C.mu);
	return ok;
}

void turn_call_start(void)
{
	turn_call_stop();
	pthread_mutex_lock(&C.mu);
	bool ok = C.have && C.expires > time(NULL) + 600;
	if (ok) {
		T.srv = C.addr;
		snprintf(T.user, sizeof T.user, "%s", C.user);
	}
	pthread_mutex_unlock(&C.mu);
	if (!ok) {
		logm("turn: no relay credentials; this call has no relay path");
		return;
	}
	T.on = true;
	T.first = 0;
	T.started = now_ms();
	T.channel = CHANNEL;
	for (int i = 0; i < LEGS; i++)
		leg_open(&T.leg[i]);
}

void turn_call_stop(void)
{
	T.on = false;
	for (int i = 0; i < LEGS; i++) {
		struct leg *l = &T.leg[i];
		if (l->fd >= 0 && l->ready)
			start_request(l, M_REFRESH); /* lifetime 0: release the allocation */
		leg_close(l, 0);
	}
	memset(&T, 0, sizeof T);
	for (int i = 0; i < LEGS; i++)
		T.leg[i].fd = -1;
}

void turn_set_peer(const char *addr)
{
	if (!T.on || !addr)
		return;
	char host[64];
	int port;
	struct sockaddr_in a = { .sin_family = AF_INET };
	if (parse_hostport(addr, host, sizeof host, &port, 0) < 0 || port <= 0 || inet_pton(AF_INET, host, &a.sin_addr) != 1)
		return;
	a.sin_port = htons((uint16_t)port);
	if (T.have_peer && T.peer.sin_addr.s_addr == a.sin_addr.s_addr && T.peer.sin_port == a.sin_port)
		return;
	/* A channel and its peer stay together for as long as the allocation lives:
	 * a new address needs a new one, and an old address its own again. Until it
	 * is bound the previous one is used. */
	int i = 0;
	while (i < T.npeers && (T.peers[i].sin_addr.s_addr != a.sin_addr.s_addr || T.peers[i].sin_port != a.sin_port))
		i++;
	if (i == MAX_PEERS)
		return;
	if (i == T.npeers)
		T.peers[T.npeers++] = a;
	T.channel = (uint16_t)(CHANNEL + i);
	T.peer = a;
	T.have_peer = true;
	for (i = 0; i < LEGS; i++) {
		struct leg *l = &T.leg[i];
		l->want = T.channel;
		l->refusals = 0;
		l->bind_at = 0;
		if (l->pending && l->req_type == M_CHANNEL_BIND)
			l->pending = false; /* for the old address */
		next_request(l);
	}
}

/* Do our packets queue up on every line that carries the call? */
bool turn_congested(void)
{
	int64_t now = now_ms();
	bool any = false;
	for (int i = 0; T.on && i < LEGS; i++) {
		const struct leg *l = &T.leg[i];
		if (!l->channel)
			continue;
		any = true;
		/* one check without an answer may just be lost, two in a row are late */
		bool late = now - l->answered > 2 * CHECK_MS + l->best_rtt + SLOW_MS;
		if (!late && l->rtt < l->best_rtt + SLOW_MS)
			return false;
	}
	return any;
}

void turn_send(const uint8_t *data, size_t len)
{
	if (len > 1400)
		return;
	uint8_t pkt[1404];
	memcpy(pkt + 4, data, len);
	put16(pkt + 2, (uint16_t)len);
	for (int i = 0; i < LEGS; i++) {
		struct leg *l = &T.leg[i];
		if (!l->ready || !l->channel)
			continue;
		put16(pkt, l->channel);
		leg_tx(l, pkt, len + 4);
	}
}

static void leg_tick(struct leg *l, int64_t now)
{
	if (l->fd < 0) {
		if (now >= l->retry_at)
			leg_open(l);
		return;
	}
	if (!l->ready) {
		if (now - l->alloc_since >= ALLOC_RETRY_MS) {
			line_failed(l->line);
			if (l->sockets <= ALLOC_SOCKETS)
				logm("turn: %s: no answer to allocate in %d ms", leg_name(l), ALLOC_RETRY_MS);
			if (l->sockets < ALLOC_SOCKETS)
				leg_open(l);
			else
				leg_close(l, now + RETRY_MS);
			return;
		}
	} else {
		bool spare = other(l)->channel;
		if (now - l->last_rx > (spare ? DEAD_MS : DEAD_LAST_MS)) {
			leg_lost(l, "nothing heard any more");
			return;
		}
		if (now - l->answered > (spare ? DEAF_MS : DEAF_LAST_MS)) {
			leg_lost(l, "nobody hears us any more");
			return;
		}
		if (l->bind_at && now >= l->bind_at) {
			l->bind_at = 0;
			next_request(l);
		}
		if (now >= l->next_check) {
			uint8_t pkt[20];
			l->next_check = now + CHECK_MS;
			unsigned c = l->checks++ % CHECKS;
			l->check[c].at = now;
			random_bytes(l->check[c].tid, 12);
			put_header(pkt, M_BINDING, 0, l->check[c].tid);
			leg_tx(l, pkt, sizeof pkt);
		}
	}
	if (l->pending && now >= l->next_tx) {
		if (l->tries >= 6) {
			leg_lost(l, "no answer to a request");
			return;
		}
		send_request(l, l->req_type, false);
	}
	if (l->ready && now >= l->next_refresh) {
		l->next_refresh = now + REFRESH_MS;
		l->refresh_wanted = true;
		l->bind_wanted = l->channel != 0;
		next_request(l);
	}
}

void turn_tick(int64_t now)
{
	if (!T.on)
		return;
	for (int i = 0; i < LEGS; i++)
		leg_tick(&T.leg[i], now);
	announce(); /* the other line's address may be due for want of the first */
}

int64_t turn_next_deadline(void)
{
	if (!T.on)
		return INT64_MAX;
	int64_t d = now_ms() + CHECK_MS;
	for (int i = 0; i < LEGS; i++) {
		const struct leg *l = &T.leg[i];
		int64_t at[3] = { l->fd < 0 ? l->retry_at : INT64_MAX, l->pending ? l->next_tx : INT64_MAX,
		                  l->fd < 0 ? INT64_MAX : l->ready ? l->next_check : l->alloc_since + ALLOC_RETRY_MS };
		for (int k = 0; k < 3; k++)
			if (at[k] < d)
				d = at[k];
	}
	return d;
}
