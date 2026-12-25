/* hedy-gateway: push notifications through the relay (protocol §6–7).
 *
 * Payloads are built (and encrypted for the device) on the event loop; a worker
 * thread POSTs them to the relay over a persistent HTTPS connection and reports
 * the APNs result back through a pipe.
 */
#include "gw.h"

#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <openssl/err.h>
#include <openssl/ssl.h>

#define QUEUE 16

struct job {
	char dev[33];     /* device id (hex) */
	int kind;         /* 0 voip, 1 alert */
	char token[200];
	char what[48];
	char *body;
};

struct result {
	char dev[33];
	int kind;
	char token[200];
	char what[48];
	int http;         /* relay HTTP status, 0 = transport failure */
	int apns;         /* APNs status from the relay */
	char reason[64];
};

static struct url relay_url;
static char gw_b64[32];
static struct job queue[QUEUE];
static int qhead, qlen;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
static int results[2] = { -1, -1 };
static bool enabled;

/* ---- worker thread ---- */

#define KEPT_TIMEOUT_MS 5000

static SSL *ssl;
static int sfd = -1;
static int on_line;

/* POST and read the response; returns HTTP status or 0. */
static int http_post(const char *path, const char *body, char *resp, size_t rcap)
{
	if (ssl && !line_ok(on_line)) {
		tls_close(ssl, sfd);
		ssl = NULL;
		sfd = -1;
	}
	bool kept = ssl != NULL; /* it may be dead without a sign: a call must not wait long for that */
	if (kept)
		tls_recv_timeout(sfd, KEPT_TIMEOUT_MS);
	else {
		ssl = tls_open(relay_url.host, relay_url.port, 10000, &sfd, &on_line);
		if (!ssl)
			return 0;
	}
	char head[512];
	int hl = snprintf(head, sizeof head,
	                  "POST %s HTTP/1.1\r\nHost: %s\r\nAuthorization: Bearer %s\r\nContent-Type: application/json\r\n"
	                  "Content-Length: %zu\r\nUser-Agent: hedy-gateway/%s\r\n\r\n",
	                  path, relay_url.host, relay_token(), strlen(body), HEDY_VERSION);
	if (tls_write_all(ssl, head, (size_t)hl) < 0 || tls_write_all(ssl, body, strlen(body)) < 0)
		goto fail;
	char buf[8192];
	size_t n = 0;
	char *end = NULL;
	while (!end && n < sizeof buf - 1) {
		int r = SSL_read(ssl, buf + n, (int)(sizeof buf - 1 - n));
		if (r <= 0) {
			if (kept && SSL_get_error(ssl, r) == SSL_ERROR_WANT_READ)
				line_failed(on_line); /* timed out: retry over another one */
			goto fail;
		}
		n += (size_t)r;
		buf[n] = 0;
		end = strstr(buf, "\r\n\r\n");
	}
	if (!end || strncmp(buf, "HTTP/1.1 ", 9))
		goto fail;
	int status = atoi(buf + 9);
	*end = 0;
	bool chunked = strcasestr(buf, "\nTransfer-Encoding: chunked") != NULL;
	bool close_after = strcasestr(buf, "\nConnection: close") != NULL;
	const char *cl = strcasestr(buf, "\nContent-Length:");
	size_t want = cl ? (size_t)atol(cl + 16) : 0;
	size_t have = n - (size_t)(end + 4 - buf);
	memmove(buf, end + 4, have);
	buf[have] = 0;
	/* read the body */
	if (chunked) {
		/* read until the terminating 0-length chunk */
		while (!strstr(buf, "\r\n0\r\n\r\n") && strncmp(buf, "0\r\n\r\n", 5) && have < sizeof buf - 1) {
			buf[have] = 0;
			if (strstr(buf, "\r\n0\r\n\r\n"))
				break;
			int r = SSL_read(ssl, buf + have, (int)(sizeof buf - 1 - have));
			if (r <= 0)
				goto fail;
			have += (size_t)r;
			buf[have] = 0;
		}
		/* de-chunk */
		size_t o = 0, i = 0;
		while (i < have) {
			size_t len = strtoul(buf + i, NULL, 16);
			char *nl = strstr(buf + i, "\r\n");
			if (!nl || !len)
				break;
			i = (size_t)(nl - buf) + 2;
			if (i + len > have)
				break;
			memmove(buf + o, buf + i, len);
			o += len;
			i += len + 2;
		}
		have = o;
	} else {
		while (have < want && have < sizeof buf - 1) {
			int r = SSL_read(ssl, buf + have, (int)(sizeof buf - 1 - have));
			if (r <= 0)
				goto fail;
			have += (size_t)r;
		}
	}
	buf[have < sizeof buf ? have : sizeof buf - 1] = 0;
	{
		size_t l = strlen(buf);
		if (l >= rcap)
			l = rcap - 1;
		memcpy(resp, buf, l);
		resp[l] = 0;
	}
	if (close_after) {
		tls_close(ssl, sfd);
		ssl = NULL;
		sfd = -1;
	}
	return status;
fail:
	tls_close(ssl, sfd);
	ssl = NULL;
	sfd = -1;
	return 0;
}

static void *worker(void *arg)
{
	(void)arg;
	for (;;) {
		pthread_mutex_lock(&mu);
		while (!qlen)
			pthread_cond_wait(&cv, &mu);
		struct job j = queue[qhead];
		qhead = (qhead + 1) % QUEUE;
		qlen--;
		pthread_mutex_unlock(&mu);

		char path[200], resp[2048] = "";
		snprintf(path, sizeof path, "%s/v1/push/%s", relay_url.path, gw_b64);
		int st = http_post(path, j.body, resp, sizeof resp);
		if (!st) /* stale keep-alive connection: one retry on a fresh one */
			st = http_post(path, j.body, resp, sizeof resp);
		struct result *r = calloc(1, sizeof *r);
		if (r) {
			snprintf(r->dev, sizeof r->dev, "%s", j.dev);
			snprintf(r->token, sizeof r->token, "%s", j.token);
			snprintf(r->what, sizeof r->what, "%s", j.what);
			r->kind = j.kind;
			r->http = st;
			/* {"status":410,"apnsId":"...","reason":"Unregistered"} */
			const char *s = strstr(resp, "\"status\":");
			r->apns = s ? atoi(s + 9) : 0;
			const char *rs = strstr(resp, "\"reason\":\"");
			if (rs)
				snprintf(r->reason, sizeof r->reason, "%.*s", (int)strcspn(rs + 10, "\""), rs + 10);
			else if (st && st != 200)
				snprintf(r->reason, sizeof r->reason, "%.*s", (int)strcspn(resp, "\r\n"), resp);
			if (write(results[1], &r, sizeof r) != sizeof r)
				free(r);
		}
		ERR_clear_error();
		free(j.body);
	}
	return NULL;
}

/* ---- event loop side ---- */

static bool last_ok; /* outcome of the latest push, for push-test */

static void on_result(int fd, short rev, void *arg)
{
	(void)rev;
	(void)arg;
	struct result *r;
	while (read(fd, &r, sizeof r) == sizeof r) {
		struct device *d = device_find_hex(r->dev);
		const char *name = d ? d->name : r->dev;
		last_ok = r->http == 200;
		if (r->http == 200) {
			logm("push %s to %s: APNs %d", r->what, name, r->apns);
		} else {
			logm("push %s to %s failed: relay %d, APNs %d %s", r->what, name, r->http, r->apns, r->reason);
			bool dead = r->apns == 410 || !strcmp(r->reason, "BadDeviceToken") || !strcmp(r->reason, "Unregistered") ||
			            !strcmp(r->reason, "DeviceTokenNotForTopic");
			if (dead && d) {
				char *tok = r->kind ? d->push_alert : d->push_voip;
				if (!strcmp(tok, r->token)) {
					tok[0] = 0;
					device_save(d);
					logm("cleared the %s push token of %s", r->kind ? "alert" : "VoIP", name);
				}
			}
		}
		free(r);
	}
}

int push_init(void)
{
	/* Pushes go to `push=` when set: a self-hosted relay without APNs
	 * credentials for the app can hand them to a push service that has them. */
	const char *service = cfg.push[0] ? cfg.push : cfg.relay;
	if (!service[0] || !strcmp(service, "off"))
		return 0;
	if (url_parse(service, &relay_url) < 0)
		return -1;
	b64url_encode(gateway_id, 16, gw_b64);
	relay_token();
	if (pipe(results) < 0)
		return -1;
	set_nonblock(results[0]);
	loop_add(results[0], POLLIN, on_result, NULL);
	pthread_t t;
	pthread_attr_t a;
	pthread_attr_init(&a);
	pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
	pthread_attr_setstacksize(&a, 256 * 1024);
	int rc = pthread_create(&t, &a, worker, NULL);
	pthread_attr_destroy(&a);
	if (rc)
		return -1;
	enabled = true;
	return 0;
}

/* nonce(12) | ChaCha20-Poly1305(k_push, nonce, json, aad = device id), base64url */
static char *seal_box(const struct device *d, json_object *o)
{
	uint8_t prk[32], k[32], nonce[12];
	hkdf_extract((const uint8_t *)"hedy push", 9, d->psk, 32, prk);
	hkdf_expand(prk, (const uint8_t *)"hedy v1 push", 12, k, 32);
	const char *js = json_object_to_json_string_ext(o, JSON_C_TO_STRING_PLAIN);
	size_t n = strlen(js);
	uint8_t *box = malloc(12 + n + 16);
	char *out = malloc((12 + n + 16) * 4 / 3 + 4);
	if (!box || !out) {
		free(box);
		free(out);
		return NULL;
	}
	random_bytes(nonce, 12);
	memcpy(box, nonce, 12);
	int cl = aead_seal(k, nonce, d->id, 16, (const uint8_t *)js, n, box + 12);
	memset(k, 0, sizeof k);
	memset(prk, 0, sizeof prk);
	if (cl < 0) {
		free(box);
		free(out);
		return NULL;
	}
	b64url_encode(box, 12 + (size_t)cl, out);
	free(box);
	return out;
}

/* Conversation id for notification grouping without revealing the number:
 * hex(HMAC-SHA-256(k_push, peer))[0..16]. */
static void thread_id(const struct device *d, const char *peer, char out[17])
{
	uint8_t prk[32], k[32], mac[32];
	hkdf_extract((const uint8_t *)"hedy push", 9, d->psk, 32, prk);
	hkdf_expand(prk, (const uint8_t *)"hedy v1 push", 12, k, 32);
	hmac_sha256(k, 32, peer, strlen(peer), mac);
	hex_encode(mac, 8, out);
}

static void enqueue(const struct device *d, int kind, const char *what, json_object *payload, const char *collapse)
{
	const char *token = kind ? d->push_alert : d->push_voip;
	if (!enabled || !token[0] || !d->topic[0]) {
		json_object_put(payload);
		return;
	}
	json_object *b = json_object_new_object();
	json_object_object_add(b, "token", json_object_new_string(token));
	json_object_object_add(b, "topic", json_object_new_string(d->topic));
	json_object_object_add(b, "type", json_object_new_string(kind ? "alert" : "voip"));
	json_object_object_add(b, "sandbox", json_object_new_boolean(d->sandbox));
	json_object_object_add(b, "payload", payload);
	if (collapse)
		json_object_object_add(b, "collapse", json_object_new_string(collapse));
	char *body = strdup(json_object_to_json_string_ext(b, JSON_C_TO_STRING_PLAIN));
	json_object_put(b);
	if (!body)
		return;
	pthread_mutex_lock(&mu);
	if (qlen == QUEUE) {
		pthread_mutex_unlock(&mu);
		logm("push queue full, dropping %s for %s", what, d->name);
		free(body);
		return;
	}
	struct job *j = &queue[(qhead + qlen) % QUEUE];
	memset(j, 0, sizeof *j);
	snprintf(j->dev, sizeof j->dev, "%s", d->id_hex);
	snprintf(j->token, sizeof j->token, "%s", token);
	snprintf(j->what, sizeof j->what, "%s", what);
	j->kind = kind;
	j->body = body;
	qlen++;
	pthread_cond_signal(&cv);
	pthread_mutex_unlock(&mu);
}

void push_incoming_call(struct device *d, const char *call_id, const char *from, const char *name)
{
	json_object *o = json_object_new_object();
	json_object_object_add(o, "t", json_object_new_string("call"));
	json_object_object_add(o, "id", json_object_new_string(call_id));
	json_object_object_add(o, "from", json_object_new_string(from));
	if (name && *name)
		json_object_object_add(o, "name", json_object_new_string(name));
	json_object_object_add(o, "time", json_object_new_int64((int64_t)time(NULL)));
	char *h = seal_box(d, o);
	json_object_put(o);
	if (!h)
		return;
	json_object *p = json_object_new_object();
	json_object_object_add(p, "h", json_object_new_string(h));
	free(h);
	enqueue(d, 0, "call", p, NULL);
}

static json_object *alert(const char *title, const char *body, const char *thread)
{
	json_object *aps = json_object_new_object(), *al = json_object_new_object();
	json_object_object_add(al, "title", json_object_new_string(title));
	json_object_object_add(al, "body", json_object_new_string(body));
	json_object_object_add(aps, "alert", al);
	json_object_object_add(aps, "mutable-content", json_object_new_int(1));
	json_object_object_add(aps, "thread-id", json_object_new_string(thread));
	json_object_object_add(aps, "sound", json_object_new_string("default"));
	return aps;
}

void push_incoming_message(struct device *d, uint64_t seq, const char *from, const char *body, int64_t t)
{
	json_object *o = json_object_new_object();
	json_object_object_add(o, "t", json_object_new_string("msg"));
	json_object_object_add(o, "seq", json_object_new_int64((int64_t)seq));
	json_object_object_add(o, "from", json_object_new_string(from));
	json_object_object_add(o, "body", json_object_new_string(body));
	json_object_object_add(o, "time", json_object_new_int64(t));
	char *h = seal_box(d, o);
	json_object_put(o);
	if (!h)
		return;
	char th[17];
	thread_id(d, from, th);
	json_object *p = json_object_new_object();
	json_object_object_add(p, "aps", alert(from, "New message", th));
	json_object_object_add(p, "h", json_object_new_string(h));
	free(h);
	enqueue(d, 1, "message", p, NULL);
}

void push_missed_call(struct device *d, const char *call_id, const char *from, int64_t t)
{
	json_object *o = json_object_new_object();
	json_object_object_add(o, "t", json_object_new_string("missed"));
	json_object_object_add(o, "id", json_object_new_string(call_id));
	json_object_object_add(o, "from", json_object_new_string(from));
	json_object_object_add(o, "time", json_object_new_int64(t));
	char *h = seal_box(d, o);
	json_object_put(o);
	if (!h)
		return;
	char th[17];
	thread_id(d, from, th);
	json_object *p = json_object_new_object();
	json_object_object_add(p, "aps", alert(from, "Missed call", th));
	json_object_object_add(p, "h", json_object_new_string(h));
	free(h);
	enqueue(d, 1, "missed call", p, call_id);
}

/* The assistant (protocol §9) needs an answer or has finished a call. */
void push_assistant(struct device *d, const char *id, const char *title, const char *body, bool question, int number)
{
	json_object *o = json_object_new_object();
	json_object_object_add(o, "t", json_object_new_string("ai"));
	json_object_object_add(o, "id", json_object_new_string(id));
	json_object_object_add(o, "title", json_object_new_string(title));
	json_object_object_add(o, "body", json_object_new_string(body));
	json_object_object_add(o, "kind", json_object_new_string(question ? "question" : "result"));
	if (question)
		json_object_object_add(o, "question", json_object_new_int(number));
	json_object_object_add(o, "time", json_object_new_int64((int64_t)time(NULL)));
	char *h = seal_box(d, o);
	json_object_put(o);
	if (!h)
		return;
	char th[17];
	thread_id(d, id, th);
	json_object *p = json_object_new_object(),
		*aps = alert("Hedy", question ? "Your assistant needs an answer" : "Your assistant has finished a call", th);
	json_object_object_add(aps, "category", json_object_new_string(question ? "AI_QUESTION" : "AI_RESULT"));
	json_object_object_add(p, "aps", aps);
	json_object_object_add(p, "h", json_object_new_string(h));
	free(h);
	enqueue(d, 1, "assistant", p, id);
}

/* CLI: send one test alert (or a VoIP call push) and wait for the result. */
int push_test(struct device *d, bool voip)
{
	if (!enabled) {
		fprintf(stderr, "push is off (no push service or relay configured)\n");
		return 1;
	}
	if (!(voip ? d->push_voip : d->push_alert)[0]) {
		fprintf(stderr, "%s has no %s push token (notifications not enabled in the app)\n", d->name, voip ? "VoIP" : "alert");
		return 1;
	}
	if (voip) {
		push_incoming_call(d, "00000000-0000-4000-8000-000000000000", "test", "Hedy test");
	} else {
		char th[17];
		thread_id(d, "test", th);
		json_object *p = json_object_new_object();
		json_object_object_add(p, "aps", alert("Hedy", "Test notification", th));
		enqueue(d, 1, "test alert", p, NULL);
	}
	struct pollfd p = { .fd = results[0], .events = POLLIN };
	if (poll(&p, 1, 30000) != 1) {
		fprintf(stderr, "no answer from the relay within 30 s\n");
		return 1;
	}
	on_result(results[0], POLLIN, NULL);
	return last_ok ? 0 : 1;
}
