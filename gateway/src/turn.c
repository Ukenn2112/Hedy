/* hedy-gateway: TURN relay for call media (protocol §5; RFC 8656 subset over UDP).
 *
 * Outside the home network the app cannot reach the media port directly. Each
 * side then holds a TURN allocation on the relay provider; they exchange relayed
 * addresses over the control channel (`relay.candidate`) and bind a channel to
 * the peer's. Media packets travel unchanged (still end-to-end encrypted) as
 * ChannelData.
 *
 * Credentials come from the relay service (`POST /v1/turn/<gw>`) and are fetched
 * by a background thread well before they expire, so a call never waits on HTTPS.
 * Everything else runs on the event loop.
 */
#include "gw.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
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
#define CHANNEL 0x4000
#define LIFETIME_S 600
#define REFRESH_MS 240000
#define CRED_TTL_S 86400
#define CRED_RENEW_S 7200
/* An Allocate unanswered this long starts over on a new socket (a new source
 * port, so a new NAT mapping and path); the call has no audio until it works. */
#define ALLOC_RETRY_MS 2000
#define ALLOC_SOCKETS 3

enum { A_USERNAME = 0x0006, A_MI = 0x0008, A_ERROR = 0x0009, A_CHANNEL = 0x000C, A_LIFETIME = 0x000D,
       A_PEER = 0x0012, A_REALM = 0x0014, A_NONCE = 0x0015, A_RELAYED = 0x0016, A_TRANSPORT = 0x0019 };
enum { M_ALLOCATE = 0x0003, M_REFRESH = 0x0004, M_CHANNEL_BIND = 0x0009 };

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
	SSL *ssl = tls_open(relay_url.host, relay_url.port, 10000, &fd);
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
				struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_DGRAM }, *ai = NULL;
				char ps[8];
				snprintf(ps, sizeof ps, "%d", port);
				if (getaddrinfo(host, ps, &hints, &ai) == 0 && ai) {
					pthread_mutex_lock(&C.mu);
					snprintf(C.host, sizeof C.host, "%s", host);
					C.port = port;
					snprintf(C.user, sizeof C.user, "%s", user);
					snprintf(C.pass, sizeof C.pass, "%s", pass);
					memcpy(&C.addr, ai->ai_addr, sizeof C.addr);
					C.expires = time(NULL) + CRED_TTL_S;
					C.have = true;
					pthread_mutex_unlock(&C.mu);
					freeaddrinfo(ai);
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

/* ---- per-call allocation (event loop) ---- */

static struct {
	int fd;
	bool on, ready, failed;
	char user[256], realm[128], nonce[256];
	uint8_t key[16];
	struct sockaddr_in srv;
	struct sockaddr_in relayed;
	struct sockaddr_in peer;
	bool have_peer, bound, bind_wanted, refresh_wanted;
	/* the one outstanding request */
	bool pending;
	uint16_t req_type;
	uint8_t tid[12];
	int tries;
	int auth_retries;
	int64_t next_tx;
	int64_t next_refresh;
	/* allocation: since when it waits for an answer, and on which socket (1..) */
	int64_t alloc_since;
	int sockets;
} T = { .fd = -1 };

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

static void send_request(uint16_t type, bool fresh)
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
		uint8_t ch[4] = { CHANNEL >> 8, CHANNEL & 0xff, 0, 0 };
		p = put_attr(p, A_CHANNEL, ch, 4);
		xor_addr(&T.peer, v);
		p = put_attr(p, A_PEER, v, 8);
	}
	if (fresh)
		random_bytes(T.tid, 12); /* a retransmission keeps its transaction id */
	if (T.realm[0]) {
		p = put_attr(p, A_USERNAME, T.user, strlen(T.user));
		p = put_attr(p, A_REALM, T.realm, strlen(T.realm));
		p = put_attr(p, A_NONCE, T.nonce, strlen(T.nonce));
		size_t mlen = (size_t)(p - pkt) - 20 + 24;
		put16(pkt, type);
		put16(pkt + 2, (uint16_t)mlen);
		pkt[4] = STUN_MAGIC >> 24;
		pkt[5] = (STUN_MAGIC >> 16) & 0xff;
		pkt[6] = (STUN_MAGIC >> 8) & 0xff;
		pkt[7] = STUN_MAGIC & 0xff;
		memcpy(pkt + 8, T.tid, 12);
		uint8_t mac[20];
		unsigned ml = 0;
		HMAC(EVP_sha1(), T.key, 16, pkt, (size_t)(p - pkt), mac, &ml);
		p = put_attr(p, A_MI, mac, 20);
	}
	put16(pkt, type);
	put16(pkt + 2, (uint16_t)((p - pkt) - 20));
	pkt[4] = STUN_MAGIC >> 24;
	pkt[5] = (STUN_MAGIC >> 16) & 0xff;
	pkt[6] = (STUN_MAGIC >> 8) & 0xff;
	pkt[7] = STUN_MAGIC & 0xff;
	memcpy(pkt + 8, T.tid, 12);
	sendto(T.fd, pkt, (size_t)(p - pkt), 0, (struct sockaddr *)&T.srv, sizeof T.srv);
	T.pending = true;
	T.req_type = type;
	T.tries++;
	T.next_tx = now_ms() + (500 << (T.tries > 4 ? 4 : T.tries - 1));
}

static void start_request(uint16_t type)
{
	T.tries = 0;
	send_request(type, true);
}

static void next_request(void)
{
	if (T.pending || !T.ready)
		return;
	if (T.refresh_wanted) {
		T.refresh_wanted = false;
		start_request(M_REFRESH);
	} else if (T.have_peer && (T.bind_wanted || !T.bound)) {
		T.bind_wanted = false;
		start_request(M_CHANNEL_BIND);
	}
}

static void announce(void)
{
	json_object *o = turn_candidate_msg();
	if (o)
		control_broadcast(o, true);
}

static void on_response(const uint8_t *pkt, size_t n)
{
	if (n < 20 || memcmp(pkt + 8, T.tid, 12) || !T.pending)
		return;
	uint16_t type = (uint16_t)(pkt[0] << 8 | pkt[1]);
	uint16_t method = type & 0x3EEF, cls = type & 0x0110;
	if (method != T.req_type)
		return;
	const uint8_t *realm = NULL, *nonce = NULL, *relayed = NULL;
	size_t realm_l = 0, nonce_l = 0, relayed_l = 0;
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
		else if (at == A_ERROR && al >= 4)
			code = v[2] * 100 + v[3];
		i += 4 + al + ((4 - al % 4) % 4);
	}
	T.pending = false;
	T.alloc_since = now_ms(); /* the server answers: give the next step its own time */
	if (cls == 0x0100)
		T.auth_retries = 0;
	if (cls == 0x0110) {
		if ((code == 401 || code == 438) && nonce && nonce_l < sizeof T.nonce && T.auth_retries++ < 3) {
			if (realm && realm_l < sizeof T.realm) {
				memcpy(T.realm, realm, realm_l);
				T.realm[realm_l] = 0;
			}
			memcpy(T.nonce, nonce, nonce_l);
			T.nonce[nonce_l] = 0;
			char pass[256];
			pthread_mutex_lock(&C.mu);
			snprintf(pass, sizeof pass, "%s", C.pass);
			pthread_mutex_unlock(&C.mu);
			char k[700];
			int kl = snprintf(k, sizeof k, "%s:%s:%s", T.user, T.realm, pass);
			unsigned dl = 0;
			EVP_Digest(k, (size_t)kl, T.key, &dl, EVP_md5(), NULL);
			memset(k, 0, sizeof k);
			memset(pass, 0, sizeof pass);
			start_request(method);
			return;
		}
		logm("turn: request 0x%03x failed (%d)", method, code);
		if (method == M_ALLOCATE)
			T.failed = true;
		return;
	}
	if (cls != 0x0100)
		return;
	if (method == M_ALLOCATE && relayed && parse_xor_addr(relayed, relayed_l, &T.relayed)) {
		T.ready = true;
		T.next_refresh = now_ms() + REFRESH_MS;
		char s[64];
		addr_str((struct sockaddr *)&T.relayed, s, sizeof s);
		logm("turn: relayed address %s", s);
		announce();
	} else if (method == M_CHANNEL_BIND) {
		if (!T.bound) {
			char s[64];
			addr_str((struct sockaddr *)&T.peer, s, sizeof s);
			logm("turn: channel bound to the app's relay %s", s);
		}
		T.bound = true;
	}
	next_request();
}

static void on_turn(int fd, short rev, void *arg)
{
	(void)rev;
	(void)arg;
	for (int burst = 0; burst < 32; burst++) {
		uint8_t pkt[1600];
		struct sockaddr_in from;
		socklen_t fl = sizeof from;
		ssize_t n = recvfrom(fd, pkt, sizeof pkt, 0, (struct sockaddr *)&from, &fl);
		if (n < 4)
			return;
		if (from.sin_addr.s_addr != T.srv.sin_addr.s_addr || from.sin_port != T.srv.sin_port)
			continue;
		if (pkt[0] >= 0x40 && pkt[0] <= 0x7F) {
			uint16_t ch = (uint16_t)(pkt[0] << 8 | pkt[1]), len = (uint16_t)(pkt[2] << 8 | pkt[3]);
			if (ch == CHANNEL && 4 + (size_t)len <= (size_t)n)
				media_from_turn(pkt + 4, len);
		} else if (pkt[0] < 2) {
			on_response(pkt, (size_t)n);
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

/* (Re)opens the allocation socket and sends a fresh Allocate on it. */
static bool alloc_on_new_socket(void)
{
	if (T.fd >= 0) {
		loop_del(T.fd);
		close(T.fd);
	}
	T.fd = socket(AF_INET, SOCK_DGRAM, 0);
	if (T.fd < 0) {
		logm("turn: socket: %s", strerror(errno));
		return false;
	}
	set_nonblock(T.fd);
	loop_add(T.fd, POLLIN, on_turn, NULL);
	T.sockets++;
	T.alloc_since = now_ms();
	start_request(M_ALLOCATE);
	return true;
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
	if (!alloc_on_new_socket())
		T.on = false;
}

void turn_call_stop(void)
{
	if (T.fd >= 0) {
		if (T.ready) {
			T.on = false;
			start_request(M_REFRESH); /* lifetime 0: release the allocation */
		}
		loop_del(T.fd);
		close(T.fd);
	}
	memset(T.key, 0, sizeof T.key);
	memset(&T, 0, sizeof T);
	T.fd = -1;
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
	T.peer = a;
	T.have_peer = true;
	T.bound = false;
	next_request();
}

json_object *turn_candidate_msg(void)
{
	if (!T.ready || call.state == CALL_IDLE)
		return NULL;
	char s[64];
	addr_str((struct sockaddr *)&T.relayed, s, sizeof s);
	json_object *o = json_object_new_object();
	json_object_object_add(o, "t", json_object_new_string("relay.candidate"));
	json_object_object_add(o, "id", json_object_new_string(call.id));
	json_object_object_add(o, "addr", json_object_new_string(s));
	return o;
}

bool turn_ready(void)
{
	return T.ready && T.bound;
}

void turn_send(const uint8_t *data, size_t len)
{
	if (!T.ready || !T.bound || len > 1400)
		return;
	uint8_t pkt[1404];
	put16(pkt, CHANNEL);
	put16(pkt + 2, (uint16_t)len);
	memcpy(pkt + 4, data, len);
	sendto(T.fd, pkt, len + 4, 0, (struct sockaddr *)&T.srv, sizeof T.srv);
}

void turn_tick(int64_t now)
{
	if (!T.on)
		return;
	if (!T.ready && !T.failed && T.pending && T.req_type == M_ALLOCATE && now - T.alloc_since >= ALLOC_RETRY_MS) {
		if (T.sockets < ALLOC_SOCKETS) {
			logm("turn: no answer to allocate in %d ms; retrying on a new socket (%d/%d)", ALLOC_RETRY_MS,
			     T.sockets + 1, ALLOC_SOCKETS);
			if (!alloc_on_new_socket()) {
				T.pending = false;
				T.failed = true;
			}
		} else {
			logm("turn: no answer to allocate on %d sockets; this call has no relay path", ALLOC_SOCKETS);
			T.pending = false;
			T.failed = true;
		}
		return;
	}
	if (T.pending && now >= T.next_tx) {
		if (T.tries >= 6) {
			logm("turn: no answer to request 0x%03x", T.req_type);
			T.pending = false;
			if (!T.ready)
				T.failed = true;
		} else {
			send_request(T.req_type, false);
		}
	}
	if (T.ready && now >= T.next_refresh) {
		T.next_refresh = now + REFRESH_MS;
		T.refresh_wanted = true;
		T.bind_wanted = T.bound;
		next_request();
	}
}

int64_t turn_next_deadline(void)
{
	if (!T.on)
		return INT64_MAX;
	int64_t d = T.ready ? T.next_refresh : INT64_MAX;
	if (T.pending && T.next_tx < d)
		d = T.next_tx;
	if (!T.ready && !T.failed && T.pending && T.req_type == M_ALLOCATE && T.alloc_since + ALLOC_RETRY_MS < d)
		d = T.alloc_since + ALLOC_RETRY_MS;
	return d;
}
