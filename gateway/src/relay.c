/* hedy-gateway: persistent WebSocket to the relay (protocol §6).
 *
 * Binary messages are conn(4) | frame. A 4-byte message closes that app
 * connection (both directions). Each conn is a virtual control session
 * (control_relay_*). The TCP/TLS/HTTP upgrade runs in a helper thread so the
 * event loop never blocks; afterwards the socket is driven non-blocking here.
 */
#include "gw.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/ssl.h>

#define PING_MS 30000
#define DEAD_MS 45000 /* a ping without an answer for this long */
/* While an app is connected this way or a call is on */
#define PING_BUSY_MS 3000
#define DEAD_BUSY_MS 6000
#define BUSY_RETRY_MS 2000 /* the longest wait before the next attempt during a call */
#define DEAD_CHECK_MS 1500 /* when there is a reason to doubt the line */
#define MOVE_MS 300000    /* a better line must have been so for this long */
#define MAX_MSG (4 + 16000 + 64)

enum { R_OFF, R_WAIT, R_CONNECTING, R_OPEN };

struct connect_result {
	SSL *ssl;
	int fd, line;
	int status;      /* HTTP status, 0 = network/TLS failure */
	uint8_t extra[4096];
	size_t nextra;
};

static struct url relay_url;
static char gw_b64[32];
static int state = R_OFF;
static int64_t next_attempt, last_ping, opened_at;
static int64_t unanswered; /* since when a ping waits for any traffic; 0: none does */
static bool doubted;
static bool refused; /* by the relay itself: a line that comes back changes nothing */
static bool again;   /* a line has come back while we were connecting over another one */
static int backoff_ms = 1000;
static int notify[2] = { -1, -1 };
static SSL *ssl;
static int sfd = -1;
static uint8_t *inbuf;
static size_t inlen, incap;
static uint8_t *outbuf;
static size_t outlen, outcap;
static uint8_t *msg;      /* reassembled fragmented message */
static size_t msglen;
static int msgop;
static bool want_write;
static int on_line;
static int64_t beaten_since;    /* another line is clearly better; 0: none */

bool relay_connected(void)
{
	return state == R_OPEN;
}

static void *connect_thread(void *arg)
{
	struct connect_result *r = arg;
	r->fd = -1;
	r->ssl = tls_open(relay_url.host, relay_url.port, 10000, &r->fd, &r->line);
	if (r->ssl) {
		uint8_t kb[16];
		char key[32], req[1024];
		random_bytes(kb, sizeof kb);
		EVP_EncodeBlock((unsigned char *)key, kb, 16);
		int n = snprintf(req, sizeof req,
		                 "GET %s/v1/gateway/%s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
		                 "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer %s\r\n"
		                 "User-Agent: hedy-gateway/%s\r\n\r\n",
		                 relay_url.path, gw_b64, relay_url.host, key, relay_token(), HEDY_VERSION);
		char resp[4096 + 1];
		size_t rl = 0;
		char *end = NULL;
		if (tls_write_all(r->ssl, req, (size_t)n) == 0) {
			while (rl < sizeof resp - 1 && !end) {
				int got = SSL_read(r->ssl, resp + rl, (int)(sizeof resp - 1 - rl));
				if (got <= 0)
					break;
				rl += (size_t)got;
				resp[rl] = 0;
				end = strstr(resp, "\r\n\r\n");
			}
		}
		if (end && !strncmp(resp, "HTTP/1.1 ", 9)) {
			r->status = atoi(resp + 9);
			/* check Sec-WebSocket-Accept = base64(SHA1(key + GUID)) */
			char src[80], want[40];
			uint8_t d[20];
			unsigned dl = 20;
			snprintf(src, sizeof src, "%s258EAFA5-E914-47DA-95CA-C5AB0DC85B11", key);
			EVP_Digest(src, strlen(src), d, &dl, EVP_sha1(), NULL);
			EVP_EncodeBlock((unsigned char *)want, d, 20);
			*end = 0;
			const char *acc = strcasestr(resp, "\nSec-WebSocket-Accept:");
			if (r->status == 101) {
				if (!acc) {
					r->status = -1;
				} else {
					acc += 22;
					while (*acc == ' ')
						acc++;
					if (strncmp(acc, want, strlen(want)))
						r->status = -1;
				}
			}
			size_t hl = (size_t)(end - resp) + 4;
			r->nextra = rl - hl;
			memcpy(r->extra, resp + hl, r->nextra);
		}
		if (r->status != 101) {
			tls_close(r->ssl, r->fd);
			r->ssl = NULL;
			r->fd = -1;
		}
	}
	ERR_clear_error();
	if (write(notify[1], &r, sizeof r) != sizeof r)
		abort();
	return NULL;
}

static void schedule_retry(const char *why, int min_ms)
{
	int64_t now = now_ms();
	if (state == R_OPEN && now - opened_at > 60000)
		backoff_ms = 1000;
	int most = call.state != CALL_IDLE ? BUSY_RETRY_MS : 60000;
	if (backoff_ms > most)
		backoff_ms = most;
	int wait = backoff_ms > min_ms ? backoff_ms : min_ms;
	if (again && !refused) {
		wait = 0;
		backoff_ms = 1000;
	}
	again = false;
	logm("relay: %s; retrying in %d s", why, wait / 1000);
	next_attempt = now + wait;
	backoff_ms = backoff_ms * 2 > most ? most : backoff_ms * 2;
	state = R_WAIT;
}

static void drop_connection(const char *why, int min_ms)
{
	if (sfd >= 0)
		loop_del(sfd);
	tls_close(ssl, sfd);
	ssl = NULL;
	sfd = -1;
	inlen = outlen = msglen = 0;
	want_write = false;
	control_relay_reset();
	schedule_retry(why, min_ms);
}

static int buf_add(uint8_t **b, size_t *len, size_t *cap, const void *d, size_t n)
{
	if (*len + n > *cap) {
		size_t c = (*len + n) * 2;
		uint8_t *nb = realloc(*b, c);
		if (!nb)
			return -1;
		*b = nb;
		*cap = c;
	}
	memcpy(*b + *len, d, n);
	*len += n;
	return 0;
}

static void flush(void)
{
	while (outlen) {
		int w = SSL_write(ssl, outbuf, (int)outlen);
		if (w <= 0) {
			int e = SSL_get_error(ssl, w);
			if (e == SSL_ERROR_WANT_WRITE || e == SSL_ERROR_WANT_READ) {
				want_write = true;
				loop_mod(sfd, POLLIN | POLLOUT);
				return;
			}
			drop_connection("write failed", 0);
			return;
		}
		memmove(outbuf, outbuf + w, outlen - (size_t)w);
		outlen -= (size_t)w;
	}
	if (want_write) {
		want_write = false;
		loop_mod(sfd, POLLIN);
	}
}

static int send_frame(int opcode, const uint8_t *a, size_t al, const uint8_t *b, size_t bl)
{
	if (state != R_OPEN)
		return -1;
	size_t n = al + bl;
	uint8_t h[14], mask[4];
	size_t hl = 0;
	h[hl++] = (uint8_t)(0x80 | opcode);
	if (n < 126) {
		h[hl++] = (uint8_t)(0x80 | n);
	} else if (n < 65536) {
		h[hl++] = 0x80 | 126;
		h[hl++] = (uint8_t)(n >> 8);
		h[hl++] = (uint8_t)n;
	} else {
		return -1;
	}
	random_bytes(mask, 4);
	memcpy(h + hl, mask, 4);
	hl += 4;
	if (outlen + hl + n > 1024 * 1024) {
		drop_connection("output backlog", 0);
		return -1;
	}
	if (buf_add(&outbuf, &outlen, &outcap, h, hl) < 0)
		return -1;
	size_t start = outlen;
	if ((al && buf_add(&outbuf, &outlen, &outcap, a, al) < 0) || (bl && buf_add(&outbuf, &outlen, &outcap, b, bl) < 0))
		return -1;
	for (size_t i = 0; i < n; i++)
		outbuf[start + i] ^= mask[i & 3];
	flush();
	return state == R_OPEN ? 0 : -1;
}

int relay_send(uint32_t conn, const uint8_t *frame, size_t n)
{
	uint8_t c[4] = { (uint8_t)(conn >> 24), (uint8_t)(conn >> 16), (uint8_t)(conn >> 8), (uint8_t)conn };
	return send_frame(2, c, 4, frame, n);
}

void relay_close_conn(uint32_t conn)
{
	uint8_t c[4] = { (uint8_t)(conn >> 24), (uint8_t)(conn >> 16), (uint8_t)(conn >> 8), (uint8_t)conn };
	send_frame(2, c, 4, NULL, 0);
}

static void on_message(int op, const uint8_t *d, size_t n)
{
	if (op != 2 || n < 4)
		return; /* text messages are not part of the protocol */
	uint32_t conn = (uint32_t)d[0] << 24 | (uint32_t)d[1] << 16 | (uint32_t)d[2] << 8 | d[3];
	if (n == 4)
		control_relay_closed(conn);
	else
		control_relay_frame(conn, d + 4, n - 4);
}

/* Parse complete frames from inbuf. Returns -1 when the connection was dropped. */
static int parse_frames(void)
{
	size_t off = 0;
	while (inlen - off >= 2) {
		const uint8_t *p = inbuf + off;
		bool fin = p[0] & 0x80;
		int op = p[0] & 0x0f;
		bool masked = p[1] & 0x80;
		uint64_t len = p[1] & 0x7f;
		size_t hl = 2;
		if (len == 126) {
			if (inlen - off < 4)
				break;
			len = (uint64_t)p[2] << 8 | p[3];
			hl = 4;
		} else if (len == 127) {
			if (inlen - off < 10)
				break;
			len = 0;
			for (int i = 0; i < 8; i++)
				len = len << 8 | p[2 + i];
			hl = 10;
		}
		if (masked)
			hl += 4;
		if (len > MAX_MSG) {
			drop_connection("oversized message", 0);
			return -1;
		}
		if (inlen - off < hl + len)
			break;
		uint8_t *pl = inbuf + off + hl;
		if (masked)
			for (uint64_t i = 0; i < len; i++)
				pl[i] ^= p[hl - 4 + (i & 3)];
		off += hl + (size_t)len;
		unanswered = 0;
		doubted = false;
		switch (op) {
		case 0x0: /* continuation */
		case 0x1:
		case 0x2:
			if (op)
				msgop = op, msglen = 0;
			if (msglen + len > MAX_MSG) {
				drop_connection("oversized message", 0);
				return -1;
			}
			{
				static uint8_t *m;
				static size_t mcap;
				if (msglen + len > mcap) {
					size_t c = msglen + len + 1024;
					uint8_t *nm = realloc(m, c);
					if (!nm) {
						drop_connection("out of memory", 0);
						return -1;
					}
					m = nm;
					mcap = c;
				}
				memcpy(m + msglen, pl, (size_t)len);
				msglen += (size_t)len;
				msg = m;
			}
			if (fin) {
				size_t ml = msglen;
				msglen = 0;
				on_message(msgop, msg, ml);
				if (state != R_OPEN)
					return -1;
			}
			break;
		case 0x8: {
			int code = len >= 2 ? pl[0] << 8 | pl[1] : 1005;
			char why[96];
			snprintf(why, sizeof why, "closed by the relay (%d %.*s)", code, len > 2 ? (int)(len - 2 > 60 ? 60 : len - 2) : 0,
			         (const char *)pl + 2);
			send_frame(8, pl, len >= 2 ? 2 : 0, NULL, 0);
			/* 4000: another gateway with our id connected; don't fight over the slot */
			refused = code == 4000;
			drop_connection(why, refused ? 300000 : 0);
			return -1;
		}
		case 0x9:
			send_frame(0xA, pl, (size_t)len, NULL, 0);
			if (state != R_OPEN)
				return -1;
			break;
		default:
			break;
		}
	}
	if (off) {
		memmove(inbuf, inbuf + off, inlen - off);
		inlen -= off;
	}
	return 0;
}

static void on_socket(int fd, short rev, void *arg)
{
	(void)fd;
	(void)arg;
	if (rev & POLLOUT)
		flush();
	if (state != R_OPEN)
		return;
	for (;;) {
		uint8_t buf[8192];
		int r = SSL_read(ssl, buf, sizeof buf);
		if (r <= 0) {
			int e = SSL_get_error(ssl, r);
			if (e == SSL_ERROR_WANT_READ)
				break;
			if (e == SSL_ERROR_WANT_WRITE) {
				loop_mod(sfd, POLLIN | POLLOUT);
				break;
			}
			drop_connection(e == SSL_ERROR_ZERO_RETURN ? "connection closed" : "read failed", 0);
			return;
		}
		if (buf_add(&inbuf, &inlen, &incap, buf, (size_t)r) < 0 || parse_frames() < 0)
			return;
	}
	if (outlen)
		flush();
}

static void on_connected(int fd, short rev, void *arg)
{
	(void)fd;
	(void)rev;
	(void)arg;
	struct connect_result *r;
	if (read(notify[0], &r, sizeof r) != sizeof r)
		return;
	if (!r->ssl) {
		refused = r->status >= 400 && r->status < 500;
		if (r->status == 403)
			drop_connection("the relay refused our gateway token (403); is another gateway using this id?", 600000);
		else if (r->status)
			drop_connection(r->status < 0 ? "bad WebSocket handshake" : "upgrade refused", 0);
		else
			drop_connection("cannot connect", 0);
		free(r);
		return;
	}
	ssl = r->ssl;
	sfd = r->fd;
	set_nonblock(sfd);
	state = R_OPEN;
	opened_at = last_ping = now_ms();
	unanswered = 0;
	doubted = refused = again = false;
	on_line = r->line;
	beaten_since = 0;
	inlen = outlen = msglen = 0;
	loop_add(sfd, POLLIN, on_socket, NULL);
	char name[64];
	line_name(on_line, name, sizeof name);
	logm("relay: connected to %s over %s", relay_url.host, name);
	control_relay_restored();
	if (state != R_OPEN) { /* that failed at once */
		free(r);
		return;
	}
	if (r->nextra && buf_add(&inbuf, &inlen, &incap, r->extra, r->nextra) == 0)
		parse_frames();
	free(r);
	/* SSL may hold decrypted bytes already */
	if (state == R_OPEN)
		on_socket(sfd, POLLIN, NULL);
}

int relay_init(void)
{
	if (!cfg.relay[0])
		return 0;
	if (url_parse(cfg.relay, &relay_url) < 0) {
		logm("bad relay URL %s (https:// expected)", cfg.relay);
		return -1;
	}
	b64url_encode(gateway_id, 16, gw_b64);
	relay_token();
	if (pipe(notify) < 0)
		return -1;
	set_nonblock(notify[0]);
	loop_add(notify[0], POLLIN, on_connected, NULL);
	state = R_WAIT;
	next_attempt = now_ms();
	return 0;
}

static void send_ping(int64_t now)
{
	last_ping = now;
	if (!unanswered)
		unanswered = now;
	send_frame(9, (const uint8_t *)"hedy", 4, NULL, 0);
}

/* A doubt is settled quickly if there is another line to go to. */
static int dead_after(bool busy)
{
	int order[MAX_LINES], n = doubted ? lines_pick(order) : 0;
	for (int i = 0; i < n; i++)
		if (order[i] != on_line && line_ok(order[i]))
			return DEAD_CHECK_MS;
	return busy ? DEAD_BUSY_MS : DEAD_MS;
}

void relay_tick(int64_t now)
{
	if (state == R_WAIT && !refused && call.state != CALL_IDLE && next_attempt > now + BUSY_RETRY_MS)
		next_attempt = now; /* waiting since before the call */
	if (state == R_WAIT && now >= next_attempt) {
		struct connect_result *r = calloc(1, sizeof *r);
		if (!r || !start_thread(connect_thread, r)) {
			free(r);
			schedule_retry("cannot start connect thread", 0);
		} else {
			state = R_CONNECTING;
		}
		return;
	}
	if (state != R_OPEN)
		return;
	bool busy = call.state != CALL_IDLE || control_relay_active();
	if (unanswered && now - unanswered > dead_after(busy)) {
		int order[MAX_LINES];
		line_failed(on_line);
		drop_connection("no traffic from the relay", 0);
		if (lines_pick(order) > 1 && line_ok(order[0])) { /* it is the line, not the relay: no reason to wait */
			next_attempt = now;
			backoff_ms = 1000;
		}
		return;
	}
	if (busy || !line_beaten(on_line)) {
		beaten_since = 0;
	} else if (!beaten_since) {
		beaten_since = now;
	} else if (now - beaten_since > MOVE_MS) {
		drop_connection("moving to a better line", 0);
		return;
	}
	if (now - last_ping >= (busy ? PING_BUSY_MS : PING_MS))
		send_ping(now);
}

void relay_retry(void)
{
	if (state == R_WAIT && !refused) {
		next_attempt = 0;
		backoff_ms = 1000;
	} else if (state == R_CONNECTING) {
		again = true;
	}
}

void relay_check(int line)
{
	if (state != R_OPEN || line != on_line || doubted)
		return;
	doubted = true;
	unanswered = 0;
	send_ping(now_ms());
}

int64_t relay_next_deadline(void)
{
	if (state == R_WAIT)
		return next_attempt;
	if (state == R_OPEN) {
		bool busy = call.state != CALL_IDLE || control_relay_active();
		int64_t d = last_ping + (busy ? PING_BUSY_MS : PING_MS);
		int64_t dead = unanswered + dead_after(busy) + 1;
		return unanswered && dead < d ? dead : d;
	}
	return INT64_MAX;
}
