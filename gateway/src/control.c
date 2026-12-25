/* hedy-gateway: control channel (protocol §2). */
#include "gw.h"

#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAX_FRAME 16000
#define IN_CAP (2 + MAX_FRAME + 64)
#define HS_TIMEOUT_MS 10000
#define IDLE_TIMEOUT_MS 120000

enum { S_HELLO, S_AUTH, S_READY };

struct session {
	bool used;
	int fd;
	int state;
	char peer[64];
	uint8_t in[IN_CAP];
	size_t inlen;
	uint8_t *out;
	size_t outlen, outcap;
	struct device *dev;
	struct device pending;
	uint8_t kc2s[32], ks2c[32];
	uint64_t rx_ctr, tx_ctr;
	int64_t deadline;
	int64_t last_rx;
	bool wants_calls, wants_msgs, wants_ai;
	bool agent;          /* the assistant (protocol §9), not an app */
	bool closing;
	bool relay;          /* virtual session over the relay WebSocket */
	bool relay_closed;   /* the relay already knows it is gone */
	uint32_t conn;
};

static struct session sessions[MAX_SESSIONS];
static int listen_fd = -1;
static bool agent_changed; /* tell the apps at the next tick */
static uint32_t cut[MAX_SESSIONS]; /* relayed apps that lost us and do not know it */

static struct session *session_alloc(void);

static void session_close(struct session *s, const char *why)
{
	if (!s->used)
		return;
	logm("control %s closed (%s)%s%s", s->peer, why, s->dev ? " device " : "", s->dev ? s->dev->name : "");
	if (s->agent)
		agent_changed = true;
	if (s->relay) {
		if (!s->relay_closed)
			relay_close_conn(s->conn);
	} else {
		loop_del(s->fd);
		close(s->fd);
	}
	free(s->out);
	memset(s, 0, sizeof *s);
	s->fd = -1;
}

static void flush_out(struct session *s)
{
	while (s->outlen) {
		ssize_t w = send(s->fd, s->out, s->outlen, 0);
		if (w < 0) {
			if (errno == EAGAIN || errno == EWOULDBLOCK)
				break;
			if (errno == EINTR)
				continue;
			session_close(s, strerror(errno));
			return;
		}
		memmove(s->out, s->out + w, s->outlen - (size_t)w);
		s->outlen -= (size_t)w;
	}
	loop_mod(s->fd, POLLIN | (s->outlen ? POLLOUT : 0));
}

static int queue_raw(struct session *s, const uint8_t *data, size_t len)
{
	if (s->relay) {
		if (relay_send(s->conn, data, len) < 0) {
			s->relay_closed = true;
			session_close(s, "relay unavailable");
			return -1;
		}
		return 0;
	}
	if (s->outlen + len + 2 > 256 * 1024) {
		session_close(s, "output backlog");
		return -1;
	}
	if (s->outlen + len + 2 > s->outcap) {
		size_t cap = (s->outlen + len + 2) * 2;
		uint8_t *nb = realloc(s->out, cap);
		if (!nb) {
			session_close(s, "out of memory");
			return -1;
		}
		s->out = nb;
		s->outcap = cap;
	}
	s->out[s->outlen++] = (uint8_t)(len >> 8);
	s->out[s->outlen++] = (uint8_t)len;
	memcpy(s->out + s->outlen, data, len);
	s->outlen += len;
	flush_out(s);
	return 0;
}

static int send_json(struct session *s, json_object *o)
{
	if (!s->used || s->state != S_READY)
		return -1;
	const char *js = json_object_to_json_string_ext(o, JSON_C_TO_STRING_PLAIN);
	size_t n = strlen(js);
	if (n > MAX_FRAME) {
		logm("control frame too large (%zu), dropped", n);
		return -1;
	}
	uint8_t ct[MAX_FRAME + 16], nonce[12];
	control_nonce(s->tx_ctr++, nonce);
	int cl = aead_seal(s->ks2c, nonce, NULL, 0, (const uint8_t *)js, n, ct);
	if (cl < 0)
		return -1;
	if (cfg.verbose > 1)
		dbg("-> %s %s", s->dev ? s->dev->name : "?", js); /* includes media keys */
	else
		dbg("-> %s %s", s->dev ? s->dev->name : "?", json_object_get_string(json_object_object_get(o, "t")));
	return queue_raw(s, ct, (size_t)cl);
}

static json_object *obj(const char *t)
{
	json_object *o = json_object_new_object();
	json_object_object_add(o, "t", json_object_new_string(t));
	return o;
}

static const char *jstr(json_object *o, const char *k)
{
	json_object *v;
	return json_object_object_get_ex(o, k, &v) && json_object_is_type(v, json_type_string) ? json_object_get_string(v) : NULL;
}

static int jint(json_object *o, const char *k)
{
	json_object *v;
	return json_object_object_get_ex(o, k, &v) ? json_object_get_int(v) : 0;
}

static struct session *agent_session(void)
{
	for (int i = 0; i < MAX_SESSIONS; i++)
		if (sessions[i].used && sessions[i].agent && sessions[i].state == S_READY && !sessions[i].closing)
			return &sessions[i];
	return NULL;
}

/* An `ai.` message: from an app to the assistant, or from it to one or all apps. */
static void forward_ai(struct session *s, const char *t, json_object *m)
{
	if (!s->agent) {
		struct session *a = agent_session();
		if (!a) {
			json_object *o = obj("ai.offline");
			send_json(s, o);
			json_object_put(o);
			return;
		}
		json_object_object_add(m, "device", json_object_new_string(s->dev->id_hex));
		send_json(a, m);
		return;
	}
	if (!strcmp(t, "ai.push")) {
		const char *id = jstr(m, "id"), *title = jstr(m, "title"), *body = jstr(m, "body"), *kind = jstr(m, "kind");
		if (!id || !title || !body || !kind)
			return;
		for (int i = 0; i < MAX_DEVICES; i++)
			/* Always, as for text messages: a suspended app can keep a socket that looks alive. */
			if (devices[i].used && devices[i].push_alert[0])
				push_assistant(&devices[i], id, title, body, !strcmp(kind, "question"), jint(m, "question"));
		return;
	}
	char to[33] = "";
	if (jstr(m, "device"))
		snprintf(to, sizeof to, "%s", jstr(m, "device"));
	json_object_object_del(m, "device");
	for (int i = 0; i < MAX_SESSIONS; i++) {
		struct session *a = &sessions[i];
		if (a->used && a->state == S_READY && !a->agent && !a->closing && (to[0] ? !strcmp(a->dev->id_hex, to) : a->wants_ai))
			send_json(a, m);
	}
}

json_object *media_json(void)
{
	json_object *m = json_object_new_object();
	char key[48];
	b64url_encode(media_key(), 32, key);
	json_object_object_add(m, "session", json_object_new_int64(media_session()));
	json_object_object_add(m, "key", json_object_new_string(key));
	json_object_object_add(m, "port", json_object_new_int(cfg.media_port));
	json_object_object_add(m, "codec", json_object_new_string("opus"));
	json_object_object_add(m, "rate", json_object_new_int(MEDIA_RATE));
	json_object_object_add(m, "ptime", json_object_new_int(FRAME_MS));
	memset(key, 0, sizeof key);
	char host[128], user[256], pass[256];
	int port;
	if (turn_credentials(host, sizeof host, &port, user, sizeof user, pass, sizeof pass)) {
		json_object *t = json_object_new_object();
		json_object_object_add(t, "host", json_object_new_string(host));
		json_object_object_add(t, "port", json_object_new_int(port));
		json_object_object_add(t, "username", json_object_new_string(user));
		json_object_object_add(t, "credential", json_object_new_string(pass));
		json_object_object_add(m, "turn", t);
		memset(pass, 0, sizeof pass);
	}
	return m;
}

static json_object *state_msg(void)
{
	bool reg;
	char number[64], access[64];
	line_state_read(&reg, number, sizeof number, access, sizeof access);
	json_object *o = obj("state"), *line = json_object_new_object();
	json_object_object_add(o, "gateway", json_object_new_string(cfg.name));
	json_object_object_add(o, "version", json_object_new_string(HEDY_VERSION));
	json_object_object_add(line, "registered", json_object_new_boolean(reg));
	if (number[0])
		json_object_object_add(line, "number", json_object_new_string(number));
	if (access[0])
		json_object_object_add(line, "access", json_object_new_string(access));
	json_object_object_add(o, "line", line);
	json_object_object_add(o, "agent", json_object_new_boolean(agent_session() != NULL));
	return o;
}

static json_object *incoming_msg(void)
{
	json_object *o = obj("call.incoming");
	json_object_object_add(o, "id", json_object_new_string(call.id));
	json_object_object_add(o, "from", json_object_new_string(call.peer));
	if (call.name[0])
		json_object_object_add(o, "name", json_object_new_string(call.name));
	json_object_object_add(o, "media", media_json());
	return o;
}

/* Re-send the state of an active call to a session that (re)connected. */
static void resend_call(struct session *s)
{
	if (call.state == CALL_IDLE || !s->wants_calls)
		return;
	if (call.answered_by && call.answered_by != s->dev)
		return;
	json_object *o;
	if (!call.outgoing) {
		o = incoming_msg();
		send_json(s, o);
		json_object_put(o);
	} else {
		o = obj("call.media");
		json_object_object_add(o, "id", json_object_new_string(call.id));
		json_object_object_add(o, "media", media_json());
		send_json(s, o);
		json_object_put(o);
		if (call.progress) {
			static const char *names[] = { "", "trying", "ringing", "early" };
			o = obj("call.progress");
			json_object_object_add(o, "id", json_object_new_string(call.id));
			json_object_object_add(o, "state", json_object_new_string(names[call.progress]));
			send_json(s, o);
			json_object_put(o);
		}
	}
	if (call.state == CALL_CONNECTED) {
		o = obj("call.connected");
		json_object_object_add(o, "id", json_object_new_string(call.id));
		send_json(s, o);
		json_object_put(o);
	}
	for (int i = 0; i < 2; i++)
		if ((o = turn_candidate_msg(i))) {
			send_json(s, o);
			json_object_put(o);
		}
}

static void handle_message(struct session *s, json_object *m)
{
	const char *t = jstr(m, "t"), *id = jstr(m, "id");
	json_object *v;
	if (!t)
		return;
	if (!strcmp(t, "hello")) {
		bool was_agent = s->agent;
		s->wants_calls = s->wants_msgs = true;
		s->wants_ai = s->agent = false;
		if (json_object_object_get_ex(m, "wants", &v) && json_object_is_type(v, json_type_array)) {
			s->wants_calls = s->wants_msgs = false;
			for (size_t i = 0; i < json_object_array_length(v); i++) {
				const char *w = json_object_get_string(json_object_array_get_idx(v, i));
				if (w && !strcmp(w, "calls")) s->wants_calls = true;
				if (w && !strcmp(w, "messages")) s->wants_msgs = true;
				if (w && !strcmp(w, "ai")) s->wants_ai = true;
				if (w && !strcmp(w, "agent")) s->agent = true;
			}
		}
		for (int i = 0; s->agent && i < MAX_SESSIONS; i++)
			if (sessions[i].used && sessions[i].agent && &sessions[i] != s)
				sessions[i].closing = true; /* one assistant: the newest */
		if (s->agent || was_agent)
			agent_changed = true;
		if (json_object_object_get_ex(m, "push", &v) && json_object_is_type(v, json_type_object)) {
			struct device *d = s->dev;
			const char *voip = jstr(v, "voip"), *alert = jstr(v, "alert"), *topic = jstr(v, "topic");
			json_object *sb;
			bool sandbox = json_object_object_get_ex(v, "sandbox", &sb) && json_object_get_boolean(sb);
			bool changed = false;
#define UPD(field, val) if ((val) && strcmp(d->field, (val))) { snprintf(d->field, sizeof d->field, "%s", (val)); changed = true; }
			UPD(push_voip, voip);
			UPD(push_alert, alert);
			UPD(topic, topic);
#undef UPD
			if (d->sandbox != sandbox) {
				d->sandbox = sandbox;
				changed = true;
			}
			if (changed && device_save(d) < 0)
				logm("cannot save device %s", d->name);
		}
		logm("hello from %s (%s, app %s)", s->dev->name, s->peer, jstr(m, "app") ? jstr(m, "app") : "?");
		json_object *st = state_msg();
		send_json(s, st);
		json_object_put(st);
		const char *to = jstr(m, "forward");
		if (s->agent && !s->relay && to) {
			int port = forward_open(to);
			if (port > 0) {
				json_object *o = obj("forward");
				json_object_object_add(o, "port", json_object_new_int(port));
				send_json(s, o);
				json_object_put(o);
			}
		}
		resend_call(s);
	} else if (!strncmp(t, "ai.", 3)) {
		forward_ai(s, t, m);
	} else if (!strcmp(t, "ping")) {
		json_object *o = obj("pong");
		if (json_object_object_get_ex(m, "n", &v))
			json_object_object_add(o, "n", json_object_get(v));
		send_json(s, o);
		json_object_put(o);
	} else if (!strcmp(t, "call.dial")) {
		const char *to = jstr(m, "to");
		const char *err = id && to ? sip_dial(id, to) : "failed";
		if (err) {
			json_object *o = obj("call.ended");
			json_object_object_add(o, "id", json_object_new_string(id ? id : ""));
			json_object_object_add(o, "reason", json_object_new_string(err));
			send_json(s, o);
			json_object_put(o);
		} else {
			call.answered_by = s->dev;
			json_object *o = obj("call.media");
			json_object_object_add(o, "id", json_object_new_string(call.id));
			json_object_object_add(o, "media", media_json());
			send_json(s, o);
			json_object_put(o);
		}
	} else if (!strcmp(t, "call.answer")) {
		if (id && sip_answer(id, s->dev) < 0) {
			json_object *o = obj("call.ended");
			json_object_object_add(o, "id", json_object_new_string(id));
			json_object_object_add(o, "reason", json_object_new_string("failed"));
			send_json(s, o);
			json_object_put(o);
		}
	} else if (!strcmp(t, "call.end")) {
		if (id)
			sip_hangup(id);
	} else if (!strcmp(t, "relay.candidate")) {
		if (id && call.state != CALL_IDLE && !strcmp(id, call.id) && (!call.answered_by || call.answered_by == s->dev))
			turn_set_peer(jstr(m, "addr"));
	} else if (!strcmp(t, "call.ack")) {
		if (id)
			sip_call_ack(id);
	} else if (!strcmp(t, "call.dtmf")) {
		const char *digits = jstr(m, "digits");
		if (id && digits && call.state != CALL_IDLE && !strcmp(id, call.id))
			media_dtmf(digits);
	} else if (!strcmp(t, "call.stats")) {
		/* The app's side of a call that ended: how it sounded there. */
		logm("app media stats: rx %d lost %d (in sound %d, longest gap %d) late %d skipped %d, jitter buffer stretched %d shrunk %d peak %d",
		     jint(m, "rx"), jint(m, "lost"), jint(m, "insound"), jint(m, "gap"), jint(m, "late"), jint(m, "skipped"),
		     jint(m, "stretched"), jint(m, "shrunk"), jint(m, "peak"));
	} else if (!strcmp(t, "call.hold")) {
		/* TODO: re-INVITE with a=sendonly; for now hold is local mute on the app. */
	} else if (!strcmp(t, "msg.send")) {
		const char *to = jstr(m, "to"), *body = jstr(m, "body");
		if (!id || !to || !body || sip_message_send(id, to, body) < 0) {
			json_object *o = obj("msg.status");
			json_object_object_add(o, "id", json_object_new_string(id ? id : ""));
			json_object_object_add(o, "status", json_object_new_string("failed"));
			json_object_object_add(o, "error", json_object_new_string("invalid request"));
			send_json(s, o);
			json_object_put(o);
		}
	} else if (!strcmp(t, "msg.sync")) {
		uint64_t after = json_object_object_get_ex(m, "after", &v) ? (uint64_t)json_object_get_int64(v) : 0, last;
		bool more;
		json_object *o = obj("msg.batch");
		json_object_object_add(o, "items", messages_after(after, 100, &last, &more));
		json_object_object_add(o, "last", json_object_new_int64((int64_t)last));
		json_object_object_add(o, "more", json_object_new_boolean(more));
		send_json(s, o);
		json_object_put(o);
	} else if (!strcmp(t, "msg.ack")) {
		uint64_t seq = json_object_object_get_ex(m, "seq", &v) ? (uint64_t)json_object_get_int64(v) : 0;
		if (seq > s->dev->acked && seq <= messages_last_seq()) {
			s->dev->acked = seq;
			device_save(s->dev);
		}
	}
}

static void handle_frame(struct session *s, const uint8_t *f, size_t n)
{
	if (s->state == S_HELLO) {
		if (n != HELLO_LEN || memcmp(f, "HDY1", 4) || f[4] != 1) {
			session_close(s, "bad hello");
			return;
		}
		struct device *d = device_lookup(f + 5);
		if (!d && device_pending_load(f + 5, &s->pending) == 0)
			d = &s->pending;
		if (!d) {
			session_close(s, "unknown device");
			return;
		}
		uint8_t priv[32], pub[32], rnd[16], shared[32];
		struct hs_keys k;
		if (x25519_keygen(priv, pub) < 0 || x25519_shared(priv, f + 21, shared) < 0) {
			memset(priv, 0, sizeof priv);
			session_close(s, "bad key");
			return;
		}
		random_bytes(rnd, 16);
		hs_derive(d->psk, f, pub, rnd, shared, &k);
		uint8_t sh[HELLO_LEN];
		memcpy(sh, "HDY1", 4);
		sh[4] = 2;
		memcpy(sh + 5, pub, 32);
		memcpy(sh + 37, rnd, 16);
		memcpy(sh + 53, k.confirm, 16);
		memcpy(s->kc2s, k.c2s, 32);
		memcpy(s->ks2c, k.s2c, 32);
		memset(&k, 0, sizeof k);
		memset(priv, 0, sizeof priv);
		memset(shared, 0, sizeof shared);
		s->dev = d;
		s->state = S_AUTH;
		queue_raw(s, sh, sizeof sh);
		return;
	}
	if (n < 16 || n > MAX_FRAME + 16) {
		session_close(s, "bad frame size");
		return;
	}
	uint8_t pt[MAX_FRAME + 1], nonce[12];
	control_nonce(s->rx_ctr++, nonce);
	int pl = aead_open(s->kc2s, nonce, NULL, 0, f, n, pt);
	if (pl < 0) {
		session_close(s, s->state == S_AUTH ? "authentication failed" : "decrypt failed");
		return;
	}
	s->last_rx = now_ms();
	pt[pl] = 0;
	json_object *m = json_tokener_parse((char *)pt);
	if (!m || !json_object_is_type(m, json_type_object)) {
		json_object_put(m);
		return;
	}
	if (s->state == S_AUTH) {
		if (s->dev == &s->pending) {
			s->dev = device_confirm(&s->pending);
			memset(&s->pending, 0, sizeof s->pending);
			if (!s->dev) {
				json_object_put(m);
				session_close(s, "could not save pairing");
				return;
			}
		}
		s->state = S_READY;
		s->wants_calls = s->wants_msgs = true;
		logm("control %s authenticated as %s", s->peer, s->dev->name);
		/* Close older sessions of the same device: the app reconnected. */
		for (int i = 0; i < MAX_SESSIONS; i++)
			if (&sessions[i] != s && sessions[i].used && sessions[i].dev == s->dev && sessions[i].state == S_READY)
				sessions[i].closing = true;
	}
	if (cfg.verbose > 1)
		dbg("<- %s %s", s->dev->name, (char *)pt);
	else
		dbg("<- %s %s", s->dev->name, jstr(m, "t") ? jstr(m, "t") : "?");
	handle_message(s, m);
	json_object_put(m);
}

static void on_session(int fd, short rev, void *arg)
{
	struct session *s = arg;
	(void)fd;
	if (rev & POLLOUT) {
		flush_out(s);
		if (!s->used)
			return;
	}
	if (!(rev & (POLLIN | POLLHUP | POLLERR)))
		return;
	ssize_t r = recv(s->fd, s->in + s->inlen, sizeof s->in - s->inlen, 0);
	if (r == 0) {
		session_close(s, "eof");
		return;
	}
	if (r < 0) {
		if (errno != EAGAIN && errno != EINTR && errno != EWOULDBLOCK)
			session_close(s, strerror(errno));
		return;
	}
	s->inlen += (size_t)r;
	size_t off = 0;
	while (s->used && s->inlen - off >= 2) {
		size_t n = (size_t)s->in[off] << 8 | s->in[off + 1];
		if (n == 0 || n > MAX_FRAME + 16) {
			session_close(s, "bad length");
			return;
		}
		if (s->inlen - off < 2 + n)
			break;
		handle_frame(s, s->in + off + 2, n);
		off += 2 + n;
	}
	if (s->used && off) {
		memmove(s->in, s->in + off, s->inlen - off);
		s->inlen -= off;
	}
}

static void on_accept(int fd, short rev, void *arg)
{
	(void)rev;
	(void)arg;
	struct sockaddr_storage ss;
	socklen_t len = sizeof ss;
	int c = accept(fd, (struct sockaddr *)&ss, &len);
	if (c < 0)
		return;
	struct session *s = session_alloc();
	if (!s) {
		close(c);
		logm("control: too many sessions");
		return;
	}
	set_nonblock(c);
	int one = 1;
	setsockopt(c, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one);
	memset(s, 0, sizeof *s);
	s->used = true;
	s->fd = c;
	s->state = S_HELLO;
	s->deadline = now_ms() + HS_TIMEOUT_MS;
	addr_str((struct sockaddr *)&ss, s->peer, sizeof s->peer);
	dbg("control connection from %s", s->peer);
	loop_add(c, POLLIN, on_session, s);
}

int control_init(void)
{
	listen_fd = open_listen_tcp(cfg.control_listen, 7788);
	if (listen_fd < 0) {
		logm("cannot listen on control address %s: %s", cfg.control_listen[0] ? cfg.control_listen : "[::]:7788",
		     strerror(errno));
		return -1;
	}
	for (int i = 0; i < MAX_SESSIONS; i++)
		sessions[i].fd = -1;
	loop_add(listen_fd, POLLIN, on_accept, NULL);
	return 0;
}

static struct session *session_alloc(void)
{
	for (int i = 0; i < MAX_SESSIONS; i++)
		if (!sessions[i].used)
			return &sessions[i];
	return NULL;
}

void control_relay_frame(uint32_t conn, const uint8_t *f, size_t n)
{
	struct session *s = NULL;
	for (int i = 0; i < MAX_SESSIONS; i++)
		if (sessions[i].used && sessions[i].relay && sessions[i].conn == conn)
			s = &sessions[i];
	if (!s) {
		s = session_alloc();
		if (!s) {
			logm("control: too many sessions, refusing relay connection %u", conn);
			relay_close_conn(conn);
			return;
		}
		memset(s, 0, sizeof *s);
		s->used = true;
		s->fd = -1;
		s->relay = true;
		s->conn = conn;
		s->state = S_HELLO;
		s->deadline = now_ms() + HS_TIMEOUT_MS;
		snprintf(s->peer, sizeof s->peer, "relay#%u", conn);
		dbg("control connection via relay (conn %u)", conn);
	}
	if (n == 0 || n > MAX_FRAME + 16) {
		session_close(s, "bad frame size");
		return;
	}
	handle_frame(s, f, n);
}

void control_relay_closed(uint32_t conn)
{
	for (int i = 0; i < MAX_SESSIONS; i++)
		if (sessions[i].used && sessions[i].relay && sessions[i].conn == conn) {
			sessions[i].relay_closed = true;
			session_close(&sessions[i], "closed by the app");
		}
}

bool control_relay_active(void)
{
	for (int i = 0; i < MAX_SESSIONS; i++)
		if (sessions[i].used && sessions[i].relay)
			return true;
	return false;
}

void control_relay_reset(void)
{
	for (int i = 0; i < MAX_SESSIONS; i++)
		if (sessions[i].used && sessions[i].relay) {
			sessions[i].relay_closed = true;
			cut[i] = sessions[i].conn;
			session_close(&sessions[i], "relay connection lost");
		}
}

/* Their sockets to the relay are still open and their sessions are not: closing
 * them makes the apps come back at once, not when they miss an answer. */
void control_relay_restored(void)
{
	for (int i = 0; i < MAX_SESSIONS; i++)
		if (cut[i]) {
			relay_close_conn(cut[i]);
			cut[i] = 0;
		}
}

bool control_from_agent(const struct sockaddr *a)
{
	struct session *s = agent_session();
	struct sockaddr_storage ss;
	socklen_t len = sizeof ss;
	return s && !s->relay && getpeername(s->fd, (struct sockaddr *)&ss, &len) == 0 &&
	       addr_same_host((struct sockaddr *)&ss, a);
}

void control_tick(int64_t now)
{
	for (int i = 0; i < MAX_SESSIONS; i++) {
		struct session *s = &sessions[i];
		if (!s->used)
			continue;
		if (s->closing)
			session_close(s, "replaced by a newer session");
		else if (s->state != S_READY && now > s->deadline)
			session_close(s, "handshake timeout");
		else if (s->state == S_READY && now - s->last_rx > IDLE_TIMEOUT_MS)
			session_close(s, "idle");
	}
	static int64_t checked;
	if (now - checked >= 5000) {
		checked = now;
		for (int i = 0; i < MAX_DEVICES; i++) {
			if (!devices[i].used || !device_revoked(&devices[i]))
				continue;
			logm("device %s was revoked", devices[i].name);
			for (int k = 0; k < MAX_SESSIONS; k++)
				if (sessions[k].used && sessions[k].dev == &devices[i])
					session_close(&sessions[k], "revoked");
			devices[i].used = false;
		}
	}
	if (agent_changed) {
		agent_changed = false;
		control_state_changed();
	}
}

void control_send_device(const struct device *d, json_object *msg, bool calls)
{
	for (int i = 0; i < MAX_SESSIONS; i++) {
		struct session *s = &sessions[i];
		if (s->used && s->state == S_READY && s->dev == d && (calls ? s->wants_calls : s->wants_msgs))
			send_json(s, msg);
	}
}

void control_broadcast(json_object *msg, bool calls)
{
	for (int i = 0; i < MAX_SESSIONS; i++) {
		struct session *s = &sessions[i];
		if (s->used && s->state == S_READY && (calls ? s->wants_calls : s->wants_msgs))
			send_json(s, msg);
	}
	json_object_put(msg);
}

void control_broadcast_except(json_object *msg, const struct device *skip)
{
	for (int i = 0; i < MAX_SESSIONS; i++) {
		struct session *s = &sessions[i];
		if (s->used && s->state == S_READY && s->dev != skip && s->wants_calls)
			send_json(s, msg);
	}
	json_object_put(msg);
}

bool control_device_online(const struct device *d)
{
	for (int i = 0; i < MAX_SESSIONS; i++)
		if (sessions[i].used && sessions[i].state == S_READY && sessions[i].dev == d)
			return true;
	return false;
}

void control_state_changed(void)
{
	control_broadcast(state_msg(), false);
	/* state goes to everyone: re-send to call-only sessions too */
	for (int i = 0; i < MAX_SESSIONS; i++) {
		struct session *s = &sessions[i];
		if (s->used && s->state == S_READY && !s->wants_msgs) {
			json_object *o = state_msg();
			send_json(s, o);
			json_object_put(o);
		}
	}
}

json_object *control_incoming_msg(void)
{
	return incoming_msg();
}
