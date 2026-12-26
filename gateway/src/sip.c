/* hedy-gateway: SIP user agent toward the local PBX (protocol §8). */
#include "gw.h"

#include <ctype.h>
#include <errno.h>
#include <poll.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

#define T1 500
#define T2 4000
#define TIMEOUT_B 32000
/* After a provisional response an INVITE waits for the far end (ringing). */
#define INVITE_PROCEEDING_MS 180000
#define REG_EXPIRES 300
#define RING_FALLBACK_MS 10000
#define TE_PT 101 /* telephone-event in our offers */
#define MAX_TRANS 16
#define CACHE 8

struct call call;

static int sip_fd = -1;
static struct sockaddr_storage srv;
static socklen_t srvlen;
static char srv_host[128];
static int srv_port;
static char local_ip[64];
static char local_host[80]; /* bracketed for IPv6 */
static int local_port;
static char domain[128];

/* ---- string builder ---- */
struct sb {
	char *p;
	size_t n, cap;
};

static void sb_printf(struct sb *b, const char *fmt, ...) PRINTF(2, 3);
static void sb_printf(struct sb *b, const char *fmt, ...)
{
	va_list ap;
	for (;;) {
		size_t room = b->cap - b->n;
		va_start(ap, fmt);
		int w = b->p ? vsnprintf(b->p + b->n, room, fmt, ap) : -1;
		va_end(ap);
		if (w >= 0 && (size_t)w < room) {
			b->n += (size_t)w;
			return;
		}
		size_t cap = b->cap ? b->cap * 2 : 1024;
		if (w >= 0 && cap < b->n + (size_t)w + 1)
			cap = b->n + (size_t)w + 1;
		char *np = realloc(b->p, cap);
		if (!np)
			abort();
		b->p = np;
		b->cap = cap;
	}
}

static void rand_hex(char *out, int bytes)
{
	uint8_t b[16];
	random_bytes(b, (size_t)bytes);
	hex_encode(b, (size_t)bytes, out);
}

/* ---- parsing ---- */

static const char *compact(const char *name)
{
	static const char *map[][2] = { { "v", "Via" },          { "f", "From" },         { "t", "To" },
		                        { "i", "Call-ID" },      { "m", "Contact" },      { "l", "Content-Length" },
		                        { "c", "Content-Type" }, { "k", "Supported" },    { "e", "Content-Encoding" },
		                        { "s", "Subject" } };
	if (strlen(name) == 1)
		for (size_t i = 0; i < sizeof map / sizeof *map; i++)
			if (!strcasecmp(name, map[i][0]))
				return map[i][1];
	return name;
}

int sip_parse(char *data, size_t len, struct sipmsg *m)
{
	memset(m, 0, sizeof *m);
	char *end = NULL;
	for (size_t i = 0; i + 3 < len; i++)
		if (!memcmp(data + i, "\r\n\r\n", 4)) {
			end = data + i;
			break;
		}
	if (!end)
		return -1;
	*end = 0;
	char *body = end + 4;
	size_t blen = len - (size_t)(body - data);
	char *save = NULL, *line = strtok_r(data, "\r\n", &save);
	if (!line)
		return -1;
	if (!strncmp(line, "SIP/2.0 ", 8)) {
		m->status = atoi(line + 8);
		const char *r = strchr(line + 8, ' ');
		snprintf(m->reason, sizeof m->reason, "%s", r ? r + 1 : "");
		if (m->status < 100 || m->status > 699)
			return -1;
	} else {
		char *sp1 = strchr(line, ' '), *sp2 = sp1 ? strchr(sp1 + 1, ' ') : NULL;
		if (!sp1 || !sp2 || strcmp(sp2 + 1, "SIP/2.0"))
			return -1;
		*sp1 = *sp2 = 0;
		m->request = true;
		snprintf(m->method, sizeof m->method, "%s", line);
		snprintf(m->uri, sizeof m->uri, "%s", sp1 + 1);
	}
	while ((line = strtok_r(NULL, "\r\n", &save)) && m->nh < 64) {
		char *c = strchr(line, ':');
		if (!c)
			continue;
		*c = 0;
		char *v = c + 1;
		while (*v == ' ' || *v == '\t')
			v++;
		char *e = line + strlen(line);
		while (e > line && (e[-1] == ' ' || e[-1] == '\t'))
			*--e = 0;
		m->h[m->nh].name = line;
		m->h[m->nh].value = v;
		m->nh++;
	}
	const char *cl = sip_hdr(m, "Content-Length");
	size_t want = cl ? (size_t)atol(cl) : blen;
	if (want > blen)
		return -1;
	m->body = body;
	m->body_len = want;
	body[want] = 0;
	return 0;
}

const char *sip_hdr(const struct sipmsg *m, const char *name)
{
	for (int i = 0; i < m->nh; i++)
		if (!strcasecmp(compact(m->h[i].name), name))
			return m->h[i].value;
	return NULL;
}

/* name=value or name="value" at a ; , or space boundary */
int sip_param(const char *hdr, const char *name, char *out, size_t n)
{
	size_t nl = strlen(name);
	if (!hdr)
		return -1;
	for (const char *p = hdr; (p = strcasestr(p, name)); p++) {
		if (p != hdr && !strchr(";, \t", p[-1]))
			continue;
		const char *v = p + nl;
		while (*v == ' ')
			v++;
		if (*v != '=')
			continue;
		v++;
		while (*v == ' ')
			v++;
		size_t o = 0;
		if (*v == '"') {
			for (v++; *v && *v != '"' && o + 1 < n; v++)
				out[o++] = *v;
		} else {
			for (; *v && !strchr(";, \t>", *v) && o + 1 < n; v++)
				out[o++] = *v;
		}
		out[o] = 0;
		return 0;
	}
	return -1;
}

/* URI from a name-addr or addr-spec */
static void hdr_uri(const char *h, char *out, size_t n)
{
	out[0] = 0;
	if (!h)
		return;
	const char *lt = strchr(h, '<');
	if (lt) {
		const char *gt = strchr(lt, '>');
		size_t l = gt ? (size_t)(gt - lt - 1) : strlen(lt + 1);
		if (l >= n)
			l = n - 1;
		memcpy(out, lt + 1, l);
		out[l] = 0;
		return;
	}
	size_t l = strcspn(h, "; ");
	if (l >= n)
		l = n - 1;
	memcpy(out, h, l);
	out[l] = 0;
}

static void uri_user(const char *uri, char *out, size_t n)
{
	out[0] = 0;
	const char *p = strchr(uri, ':');
	p = p ? p + 1 : uri;
	size_t l = strcspn(p, "@;>");
	if (!strchr(p, '@'))
		l = 0;
	if (l >= n)
		l = n - 1;
	memcpy(out, p, l);
	out[l] = 0;
}

static void display_name(const char *h, char *out, size_t n)
{
	out[0] = 0;
	if (!h)
		return;
	while (*h == ' ')
		h++;
	if (*h == '"') {
		size_t o = 0;
		for (h++; *h && *h != '"' && o + 1 < n; h++) {
			if (*h == '\\' && h[1])
				h++;
			out[o++] = *h;
		}
		out[o] = 0;
		return;
	}
	const char *lt = strchr(h, '<');
	if (!lt)
		return;
	size_t l = (size_t)(lt - h);
	while (l && h[l - 1] == ' ')
		l--;
	if (l >= n)
		l = n - 1;
	memcpy(out, h, l);
	out[l] = 0;
}

struct sdp {
	char ip[64];
	int port;
	bool pcmu;
	int l16_pt; /* L16/16000 mono, -1: not there */
	int te_pt;
};

static int sdp_parse(const char *body, struct sdp *s)
{
	memset(s, 0, sizeof *s);
	s->te_pt = s->l16_pt = -1;
	if (!body || !*body)
		return -1;
	char *copy = strdup(body), *save = NULL;
	bool in_audio = false, listed[128] = { false };
	char sess_ip[64] = "";
	for (char *l = strtok_r(copy, "\r\n", &save); l; l = strtok_r(NULL, "\r\n", &save)) {
		if (!strncmp(l, "m=", 2)) {
			in_audio = !strncmp(l, "m=audio ", 8) && !s->port;
			if (in_audio) {
				s->port = atoi(l + 8);
				const char *p = strstr(l, "RTP/AVP");
				if (p)
					for (p += 7; *p;) {
						while (*p == ' ')
							p++;
						if (!*p)
							break;
						int pt = isdigit((unsigned char)*p) ? atoi(p) : -1;
						if (pt >= 0 && pt < 128)
							listed[pt] = true;
						p += strcspn(p, " ");
					}
			}
		} else if (!strncmp(l, "c=IN IP", 7) && strlen(l) > 9) {
			snprintf(in_audio ? s->ip : sess_ip, sizeof s->ip, "%s", l + 9);
		} else if (in_audio && !strncmp(l, "a=rtpmap:", 9)) {
			int pt = atoi(l + 9);
			const char *enc = strchr(l, ' ');
			if (!enc || pt < 96 || pt > 127 || !listed[pt])
				continue;
			if (!strncasecmp(enc + 1, "telephone-event/8000", 20) && pt != s->l16_pt)
				s->te_pt = pt;
			else if ((!strcasecmp(enc + 1, "L16/16000") || !strcasecmp(enc + 1, "L16/16000/1")) && s->l16_pt < 0 && pt != s->te_pt)
				s->l16_pt = pt;
		}
	}
	s->pcmu = listed[0];
	if (!s->ip[0])
		snprintf(s->ip, sizeof s->ip, "%s", sess_ip);
	free(copy);
	return s->ip[0] && s->port > 0 ? 0 : -1;
}

void sip_digest_response(const char *user, const char *realm, const char *pass, const char *method,
                         const char *uri, const char *nonce, const char *qop, const char *nc,
                         const char *cnonce, char out[33])
{
	char a[512], ha1[33], ha2[33];
	snprintf(a, sizeof a, "%s:%s:%s", user, realm, pass);
	md5_hex(a, ha1);
	snprintf(a, sizeof a, "%s:%s", method, uri);
	md5_hex(a, ha2);
	if (qop && *qop)
		snprintf(a, sizeof a, "%s:%s:%s:%s:%s:%s", ha1, nonce, nc, cnonce, qop, ha2);
	else
		snprintf(a, sizeof a, "%s:%s:%s", ha1, nonce, ha2);
	md5_hex(a, out);
}

/* Authorization header for a 401/407 challenge; empty if none usable. */
static void make_auth(const struct sipmsg *r, const char *method, const char *uri, char *out, size_t n)
{
	out[0] = 0;
	bool proxy = r->status == 407;
	const char *ch = sip_hdr(r, proxy ? "Proxy-Authenticate" : "WWW-Authenticate");
	if (!ch || strncasecmp(ch, "Digest", 6))
		return;
	char realm[128] = "", nonce[256] = "", qop[64] = "", opaque[256] = "", alg[32] = "";
	sip_param(ch, "realm", realm, sizeof realm);
	sip_param(ch, "nonce", nonce, sizeof nonce);
	sip_param(ch, "qop", qop, sizeof qop);
	sip_param(ch, "opaque", opaque, sizeof opaque);
	sip_param(ch, "algorithm", alg, sizeof alg);
	if (alg[0] && strcasecmp(alg, "MD5"))
		return;
	bool use_qop = qop[0] && strcasestr(qop, "auth") != NULL;
	char cnonce[17], resp[33];
	rand_hex(cnonce, 8);
	sip_digest_response(cfg.sip_user, realm, cfg.sip_password, method, uri, nonce, use_qop ? "auth" : NULL,
	                    "00000001", cnonce, resp);
	int w = snprintf(out, n, "%s: Digest username=\"%s\", realm=\"%s\", nonce=\"%s\", uri=\"%s\", response=\"%s\", algorithm=MD5",
	                 proxy ? "Proxy-Authorization" : "Authorization", cfg.sip_user, realm, nonce, uri, resp);
	if (use_qop)
		w += snprintf(out + w, n - (size_t)w, ", qop=auth, nc=00000001, cnonce=\"%s\"", cnonce);
	if (opaque[0])
		snprintf(out + w, n - (size_t)w, ", opaque=\"%s\"", opaque);
}

/* ---- transport ---- */

static void send_to(const struct sockaddr *to, socklen_t tl, const char *p, size_t n)
{
	if (sendto(sip_fd, p, n, 0, to, tl) < 0)
		logm("SIP send failed: %s", strerror(errno));
	if (cfg.verbose > 1)
		dbg("SIP >>>\n%.*s", (int)n, p);
}

/* ---- response cache for retransmitted requests ---- */
static struct {
	char key[96];
	char *p;
	size_t n;
} cache[CACHE];
static int cache_next;

static void cache_put(const char *branch, const char *method, const char *p, size_t n)
{
	char key[96];
	snprintf(key, sizeof key, "%s %s", branch, method);
	for (int i = 0; i < CACHE; i++)
		if (cache[i].p && !strcmp(cache[i].key, key)) {
			free(cache[i].p);
			cache[i].p = NULL;
		}
	int i = cache_next++ % CACHE;
	free(cache[i].p);
	snprintf(cache[i].key, sizeof cache[i].key, "%s", key);
	cache[i].p = malloc(n);
	if (cache[i].p)
		memcpy(cache[i].p, p, n);
	cache[i].n = n;
}

static bool cache_resend(const char *branch, const char *method)
{
	char key[96];
	snprintf(key, sizeof key, "%s %s", branch, method);
	for (int i = 0; i < CACHE; i++)
		if (cache[i].p && !strcmp(cache[i].key, key)) {
			send_to((struct sockaddr *)&srv, srvlen, cache[i].p, cache[i].n);
			return true;
		}
	return false;
}

/* ---- client transactions ---- */

enum kind { K_REGISTER, K_INVITE, K_BYE, K_CANCEL, K_MESSAGE };

struct ctrans {
	bool used;
	enum kind kind;
	char branch[40];
	char callid[128];
	uint32_t cseq;
	char *pkt;
	size_t len;
	int64_t next, deadline;
	int interval;
	bool provisional;
	bool cancel_on_prov;
	int auth_tries;
	char ref[48];   /* message id */
	char to[64];    /* message / invite target */
	char *body;     /* message body */
	char ftag[24];
	char ruri[200];
};
static struct ctrans trans[MAX_TRANS];

static struct ctrans *trans_new(enum kind k)
{
	for (int i = 0; i < MAX_TRANS; i++)
		if (!trans[i].used) {
			memset(&trans[i], 0, sizeof trans[i]);
			trans[i].used = true;
			trans[i].kind = k;
			return &trans[i];
		}
	/* Evict the oldest-deadline transaction. */
	struct ctrans *o = &trans[0];
	for (int i = 1; i < MAX_TRANS; i++)
		if (trans[i].deadline < o->deadline)
			o = &trans[i];
	free(o->pkt);
	free(o->body);
	memset(o, 0, sizeof *o);
	o->used = true;
	o->kind = k;
	return o;
}

static void trans_free(struct ctrans *t)
{
	free(t->pkt);
	free(t->body);
	memset(t, 0, sizeof *t);
}

static void trans_send(struct ctrans *t, struct sb *b)
{
	free(t->pkt);
	t->pkt = b->p;
	t->len = b->n;
	t->interval = T1;
	t->next = now_ms() + T1;
	t->deadline = now_ms() + TIMEOUT_B;
	t->provisional = false;
	send_to((struct sockaddr *)&srv, srvlen, t->pkt, t->len);
}

static void via(struct sb *b, const char *branch)
{
	sb_printf(b, "Via: SIP/2.0/UDP %s:%d;branch=z9hG4bK%s;rport\r\n", local_host, local_port, branch);
}

static void common_tail(struct sb *b, const char *ctype, const char *body)
{
	sb_printf(b, "User-Agent: hedy-gateway/%s\r\n", HEDY_VERSION);
	if (ctype)
		sb_printf(b, "Content-Type: %s\r\n", ctype);
	sb_printf(b, "Content-Length: %zu\r\n\r\n%s", body ? strlen(body) : 0, body ? body : "");
}

/* ---- registration ---- */
static bool registered;
static char reg_callid[96], reg_tag[24];
static uint32_t reg_cseq;
static int64_t reg_next;
static bool reg_in_flight;

const char *sip_local_ip(void)
{
	return local_ip;
}

bool sip_registered(void)
{
	return registered;
}

static void set_registered(bool r)
{
	if (r != registered) {
		registered = r;
		logm("SIP registration %s", r ? "active" : "lost");
		control_state_changed();
	}
}

static void send_register(const char *auth)
{
	struct ctrans *t = NULL;
	for (int i = 0; i < MAX_TRANS; i++)
		if (trans[i].used && trans[i].kind == K_REGISTER)
			t = &trans[i];
	int tries = t ? t->auth_tries : 0;
	if (t)
		trans_free(t);
	t = trans_new(K_REGISTER);
	t->auth_tries = auth && *auth ? tries + 1 : 0;
	rand_hex(t->branch, 8);
	snprintf(t->callid, sizeof t->callid, "%s", reg_callid);
	t->cseq = ++reg_cseq;
	struct sb b = { 0 };
	sb_printf(&b, "REGISTER sip:%s SIP/2.0\r\n", domain);
	via(&b, t->branch);
	sb_printf(&b, "Max-Forwards: 70\r\nFrom: <sip:%s@%s>;tag=%s\r\nTo: <sip:%s@%s>\r\n", cfg.sip_user, domain, reg_tag,
	          cfg.sip_user, domain);
	sb_printf(&b, "Call-ID: %s\r\nCSeq: %u REGISTER\r\n", reg_callid, t->cseq);
	sb_printf(&b, "Contact: <sip:%s@%s:%d>\r\nExpires: %d\r\n", cfg.sip_user, local_host, local_port, REG_EXPIRES);
	sb_printf(&b, "Allow: INVITE, ACK, CANCEL, BYE, OPTIONS, MESSAGE, NOTIFY, INFO\r\n");
	if (auth && *auth)
		sb_printf(&b, "%s\r\n", auth);
	common_tail(&b, NULL, NULL);
	trans_send(t, &b);
	reg_in_flight = true;
}

static void on_register_response(struct ctrans *t, const struct sipmsg *r)
{
	if (r->status < 200)
		return;
	if ((r->status == 401 || r->status == 407) && t->auth_tries < 2) {
		char auth[1024], uri[160];
		snprintf(uri, sizeof uri, "sip:%s", domain);
		make_auth(r, "REGISTER", uri, auth, sizeof auth);
		if (auth[0]) {
			send_register(auth);
			return;
		}
	}
	reg_in_flight = false;
	trans_free(t);
	if (r->status >= 200 && r->status < 300) {
		int exp = REG_EXPIRES;
		char v[16];
		const char *ex = sip_hdr(r, "Expires");
		if (sip_param(sip_hdr(r, "Contact"), "expires", v, sizeof v) == 0)
			exp = atoi(v);
		else if (ex)
			exp = atoi(ex);
		if (exp < 30)
			exp = 30;
		reg_next = now_ms() + (int64_t)exp * 500;
		set_registered(true);
	} else {
		logm("REGISTER failed: %d %s", r->status, r->reason);
		set_registered(false);
		reg_next = now_ms() + 30000;
	}
}

/* ---- dialog of the single call ---- */
static struct {
	char callid[128];
	char local[320];  /* our From/To header value with tag */
	char remote[320]; /* their header value with tag (once known) */
	char target[256]; /* remote target URI */
	uint32_t lcseq;
	/* incoming INVITE, to build responses */
	char vias[1024];
	char inv_cseq[48];
	char inv_from[320];
	char inv_to[320];
	char inv_branch[64];
	bool ringing_sent;
	int64_t ring_deadline;
	/* 200 OK retransmission until ACK */
	char *ok;
	size_t oklen;
	int64_t ok_next, ok_deadline;
	int ok_interval;
	/* outgoing */
	struct ctrans *inv;
	struct { /* what our SDP names; the first is preferred */
		int l16_pt; /* -1: no L16/16000 */
		bool pcmu;
		int te_pt;
	} codecs;
	char sdp_o[32];
	unsigned sdp_ver;
	bool pushed[MAX_DEVICES];
} D;

static void sdp_body(struct sb *b)
{
	if (!D.sdp_o[0])
		snprintf(D.sdp_o, sizeof D.sdp_o, "%u", random_u32() & 0x7fffffff);
	const char *ipv = strchr(local_ip, ':') ? "IP6" : "IP4";
	int l16 = D.codecs.l16_pt, te = D.codecs.te_pt;
	sb_printf(b, "v=0\r\no=hedy %s %u IN %s %s\r\ns=hedy\r\nc=IN %s %s\r\nt=0 0\r\nm=audio %d RTP/AVP", D.sdp_o, D.sdp_ver,
	          ipv, local_ip, ipv, local_ip, media_rtp_port());
	if (l16 >= 0)
		sb_printf(b, " %d", l16);
	if (D.codecs.pcmu)
		sb_printf(b, " 0");
	if (te >= 0)
		sb_printf(b, " %d", te);
	sb_printf(b, "\r\n");
	if (l16 >= 0)
		sb_printf(b, "a=rtpmap:%d L16/16000\r\n", l16);
	if (D.codecs.pcmu)
		sb_printf(b, "a=rtpmap:0 PCMU/8000\r\n");
	if (te >= 0)
		sb_printf(b, "a=rtpmap:%d telephone-event/8000\r\na=fmtp:%d 0-16\r\n", te, te);
	sb_printf(b, "a=ptime:20\r\na=sendrecv\r\n");
}

/* Offer both codecs; the PBX's answer decides. */
static void offer_codecs(void)
{
	D.codecs.l16_pt = L16_PT;
	D.codecs.pcmu = true;
	D.codecs.te_pt = TE_PT;
}

/* Settle for one codec of the PBX's SDP: L16 if it is there, but a call that runs keeps the one it has. False if there is none for us. */
static bool choose_codec(const struct sdp *s, bool keep_pcmu)
{
	if (s->l16_pt < 0 && !s->pcmu)
		return false;
	D.codecs.pcmu = s->pcmu && (s->l16_pt < 0 || keep_pcmu);
	D.codecs.l16_pt = D.codecs.pcmu ? -1 : s->l16_pt;
	D.codecs.te_pt = s->te_pt;
	media_set_pbx(s->ip, s->port, s->te_pt, D.codecs.l16_pt);
	return true;
}

static void call_reset(void)
{
	free(D.ok);
	memset(&D, 0, sizeof D);
	memset(&call, 0, sizeof call);
	call.state = CALL_IDLE;
}

static json_object *mk(const char *t, const char *id)
{
	json_object *o = json_object_new_object();
	json_object_object_add(o, "t", json_object_new_string(t));
	json_object_object_add(o, "id", json_object_new_string(id));
	return o;
}

/* End the call toward the apps and release media. */
static void call_finish(const char *reason, int code)
{
	if (call.state == CALL_IDLE)
		return;
	if (code)
		logm("call %s ended: %s (%d)", call.id, reason, code);
	else
		logm("call %s ended: %s", call.id, reason);
	json_object *o = mk("call.ended", call.id);
	json_object_object_add(o, "reason", json_object_new_string(reason));
	if (code)
		json_object_object_add(o, "code", json_object_new_int(code));
	control_broadcast(o, true);
	/* A call that rang via push and was never answered anywhere: missed-call alert. */
	if (!call.outgoing && call.state == CALL_IN_RINGING && (!strcmp(reason, "cancelled") || !strcmp(reason, "failed")))
		for (int i = 0; i < MAX_DEVICES; i++)
			if (D.pushed[i] && devices[i].used)
				push_missed_call(&devices[i], call.id, call.peer, (int64_t)time(NULL));
	media_call_stop();
	call_reset();
}

static const char *status_reason(int code)
{
	switch (code) {
	case 486:
	case 600:
		return "busy";
	case 403: /* Asterisk passes the network's 603 Decline on as 403 (Q.850 21) */
	case 603:
		return "rejected";
	case 404:
	case 408:
	case 410:
	case 480:
	case 484:
	case 604:
		return "unreachable";
	case 487:
		return "cancelled";
	default:
		return "failed";
	}
}

/* Send a response to the request m (to the PBX). */
static void respond(const struct sipmsg *m, int code, const char *reason, const char *totag, const char *extra,
                    const char *ctype, const char *body)
{
	struct sb b = { 0 };
	sb_printf(&b, "SIP/2.0 %d %s\r\n", code, reason);
	for (int i = 0; i < m->nh; i++)
		if (!strcasecmp(compact(m->h[i].name), "Via"))
			sb_printf(&b, "Via: %s\r\n", m->h[i].value);
	const char *to = sip_hdr(m, "To");
	char tag[64];
	sb_printf(&b, "From: %s\r\n", sip_hdr(m, "From"));
	if (totag && sip_param(to, "tag", tag, sizeof tag) < 0)
		sb_printf(&b, "To: %s;tag=%s\r\n", to, totag);
	else
		sb_printf(&b, "To: %s\r\n", to);
	sb_printf(&b, "Call-ID: %s\r\nCSeq: %s\r\n", sip_hdr(m, "Call-ID"), sip_hdr(m, "CSeq"));
	if (extra)
		sb_printf(&b, "%s", extra);
	common_tail(&b, ctype, body);
	send_to((struct sockaddr *)&srv, srvlen, b.p, b.n);
	char branch[64] = "";
	sip_param(sip_hdr(m, "Via"), "branch", branch, sizeof branch);
	cache_put(branch, m->method, b.p, b.n);
	free(b.p);
}

/* Response to the saved incoming INVITE. */
static void respond_invite(int code, const char *reason, bool with_sdp)
{
	struct sb b = { 0 };
	sb_printf(&b, "SIP/2.0 %d %s\r\n%s", code, reason, D.vias);
	sb_printf(&b, "From: %s\r\nTo: %s\r\nCall-ID: %s\r\nCSeq: %s\r\n", D.remote, D.local, D.callid, D.inv_cseq);
	if (code >= 180 && code < 300)
		sb_printf(&b, "Contact: <sip:%s@%s:%d>\r\n", cfg.sip_user, local_host, local_port);
	if (code == 200)
		sb_printf(&b, "Allow: INVITE, ACK, CANCEL, BYE, OPTIONS, MESSAGE, NOTIFY, INFO\r\n");
	if (with_sdp) {
		struct sb s = { 0 };
		sdp_body(&s);
		common_tail(&b, "application/sdp", s.p);
		free(s.p);
	} else {
		common_tail(&b, NULL, NULL);
	}
	send_to((struct sockaddr *)&srv, srvlen, b.p, b.n);
	cache_put(D.inv_branch, "INVITE", b.p, b.n);
	if (code == 200) {
		free(D.ok);
		D.ok = b.p;
		D.oklen = b.n;
		D.ok_interval = T1;
		D.ok_next = now_ms() + T1;
		D.ok_deadline = now_ms() + TIMEOUT_B;
	} else {
		free(b.p);
	}
}

/* In-dialog request (BYE, ACK for 2xx) using the dialog state. */
static void dialog_request(const char *method, uint32_t cseq, struct ctrans *t)
{
	char branch[24];
	rand_hex(branch, 8);
	struct sb b = { 0 };
	sb_printf(&b, "%s %s SIP/2.0\r\n", method, D.target[0] ? D.target : D.inv ? D.inv->ruri : "sip:invalid");
	via(&b, t ? t->branch : branch);
	sb_printf(&b, "Max-Forwards: 70\r\nFrom: %s\r\nTo: %s\r\nCall-ID: %s\r\nCSeq: %u %s\r\n", D.local, D.remote,
	          D.callid, cseq, method);
	common_tail(&b, NULL, NULL);
	if (t)
		trans_send(t, &b);
	else {
		send_to((struct sockaddr *)&srv, srvlen, b.p, b.n);
		free(b.p);
	}
}

static void send_bye(void)
{
	struct ctrans *t = trans_new(K_BYE);
	rand_hex(t->branch, 8);
	snprintf(t->callid, sizeof t->callid, "%s", D.callid);
	t->cseq = ++D.lcseq;
	dialog_request("BYE", t->cseq, t);
}

/* ACK (and optionally BYE) for a 2xx to an INVITE whose dialog we no longer track. */
static void ack_stray_2xx(const struct sipmsg *r, bool bye)
{
	char target[256], branch[24];
	hdr_uri(sip_hdr(r, "Contact"), target, sizeof target);
	if (!target[0])
		return;
	unsigned cseq = (unsigned)atoi(sip_hdr(r, "CSeq") ? sip_hdr(r, "CSeq") : "1");
	for (int pass = 0; pass < (bye ? 2 : 1); pass++) {
		const char *method = pass ? "BYE" : "ACK";
		rand_hex(branch, 8);
		struct sb b = { 0 };
		sb_printf(&b, "%s %s SIP/2.0\r\n", method, target);
		via(&b, branch);
		sb_printf(&b, "Max-Forwards: 70\r\nFrom: %s\r\nTo: %s\r\nCall-ID: %s\r\nCSeq: %u %s\r\n", sip_hdr(r, "From"),
		          sip_hdr(r, "To"), sip_hdr(r, "Call-ID"), pass ? cseq + 1 : cseq, method);
		common_tail(&b, NULL, NULL);
		send_to((struct sockaddr *)&srv, srvlen, b.p, b.n);
		free(b.p);
	}
}

/* ACK for a non-2xx final response: same branch as the INVITE. */
static void ack_non2xx(struct ctrans *t, const struct sipmsg *r)
{
	struct sb b = { 0 };
	sb_printf(&b, "ACK %s SIP/2.0\r\n", t->ruri);
	via(&b, t->branch);
	sb_printf(&b, "Max-Forwards: 70\r\nFrom: %s\r\nTo: %s\r\nCall-ID: %s\r\nCSeq: %u ACK\r\n", sip_hdr(r, "From"),
	          sip_hdr(r, "To"), sip_hdr(r, "Call-ID"), t->cseq);
	common_tail(&b, NULL, NULL);
	send_to((struct sockaddr *)&srv, srvlen, b.p, b.n);
	free(b.p);
}

static void send_cancel(struct ctrans *t)
{
	struct ctrans *c = trans_new(K_CANCEL);
	snprintf(c->branch, sizeof c->branch, "%s", t->branch);
	snprintf(c->callid, sizeof c->callid, "%s", t->callid);
	c->cseq = t->cseq;
	struct sb b = { 0 };
	sb_printf(&b, "CANCEL %s SIP/2.0\r\n", t->ruri);
	via(&b, t->branch);
	sb_printf(&b, "Max-Forwards: 70\r\nFrom: <sip:%s@%s>;tag=%s\r\nTo: <%s>\r\nCall-ID: %s\r\nCSeq: %u CANCEL\r\n",
	          cfg.sip_user, domain, t->ftag, t->ruri, t->callid, t->cseq);
	common_tail(&b, NULL, NULL);
	trans_send(c, &b);
	t->cancel_on_prov = false;
}

static void send_invite(struct ctrans *old, const char *auth)
{
	struct ctrans *t = trans_new(K_INVITE);
	if (old) {
		snprintf(t->callid, sizeof t->callid, "%s", old->callid);
		snprintf(t->ftag, sizeof t->ftag, "%s", old->ftag);
		snprintf(t->ruri, sizeof t->ruri, "%s", old->ruri);
		snprintf(t->to, sizeof t->to, "%s", old->to);
		t->cseq = old->cseq + 1;
		t->auth_tries = old->auth_tries + 1;
		trans_free(old);
	} else {
		snprintf(t->callid, sizeof t->callid, "%s", D.callid);
		rand_hex(t->ftag, 8);
		snprintf(t->ruri, sizeof t->ruri, "sip:%.40s@%.150s", call.peer, domain);
		snprintf(t->to, sizeof t->to, "%s", call.peer);
		t->cseq = 1;
	}
	rand_hex(t->branch, 8);
	D.inv = t;
	D.lcseq = t->cseq;
	snprintf(D.local, sizeof D.local, "<sip:%s@%s>;tag=%s", cfg.sip_user, domain, t->ftag);
	struct sb b = { 0 };
	sb_printf(&b, "INVITE %s SIP/2.0\r\n", t->ruri);
	via(&b, t->branch);
	sb_printf(&b, "Max-Forwards: 70\r\nFrom: %s\r\nTo: <%s>\r\nCall-ID: %s\r\nCSeq: %u INVITE\r\n", D.local, t->ruri,
	          t->callid, t->cseq);
	sb_printf(&b, "Contact: <sip:%s@%s:%d>\r\n", cfg.sip_user, local_host, local_port);
	sb_printf(&b, "Allow: INVITE, ACK, CANCEL, BYE, OPTIONS, MESSAGE, NOTIFY, INFO\r\n");
	if (auth && *auth)
		sb_printf(&b, "%s\r\n", auth);
	struct sb s = { 0 };
	sdp_body(&s);
	common_tail(&b, "application/sdp", s.p);
	free(s.p);
	trans_send(t, &b);
}

static void progress(const char *state, int level)
{
	if (call.progress >= level && level != 3)
		return;
	call.progress = level;
	json_object *o = mk("call.progress", call.id);
	json_object_object_add(o, "state", json_object_new_string(state));
	control_broadcast(o, true);
}

/* The PBX's answer to our offer. */
static void apply_answer(const struct sipmsg *r)
{
	struct sdp s;
	if (r->body_len && sdp_parse(r->body, &s) == 0 && !choose_codec(&s, false))
		logm("the PBX's answer has neither L16/16000 nor PCMU: no audio");
}

static void on_invite_response(struct ctrans *t, const struct sipmsg *r)
{
	bool ours = call.state != CALL_IDLE && call.outgoing && D.inv == t;
	if (r->status < 200) {
		if (!t->provisional)
			t->deadline = now_ms() + INVITE_PROCEEDING_MS;
		t->provisional = true;
		if (t->cancel_on_prov) {
			send_cancel(t);
			return;
		}
		if (!ours)
			return;
		char tag[64];
		if (sip_param(sip_hdr(r, "To"), "tag", tag, sizeof tag) == 0)
			snprintf(D.remote, sizeof D.remote, "%s", sip_hdr(r, "To"));
		if (r->status == 100) {
			progress("trying", 1);
		} else if (r->status == 183 && r->body_len) {
			apply_answer(r);
			media_pbx_enable(true);
			if (call.state == CALL_OUT_DIALING)
				call.state = CALL_OUT_EARLY;
			progress("early", 3);
		} else {
			progress("ringing", 2);
		}
		return;
	}
	if (r->status < 300) {
		if (!ours || call.state == CALL_CONNECTED) {
			if (ours) {
				dialog_request("ACK", t->cseq, NULL); /* retransmitted 200 */
			} else {
				logm("stray 200 for an INVITE we no longer want: ACK + BYE");
				ack_stray_2xx(r, true);
			}
			return;
		}
		snprintf(D.remote, sizeof D.remote, "%s", sip_hdr(r, "To"));
		hdr_uri(sip_hdr(r, "Contact"), D.target, sizeof D.target);
		apply_answer(r);
		dialog_request("ACK", t->cseq, NULL);
		media_pbx_enable(true);
		call.state = CALL_CONNECTED;
		logm("call %s connected", call.id);
		control_broadcast(mk("call.connected", call.id), true);
		/* Keep the transaction a little to ACK retransmitted 200s. */
		t->deadline = now_ms() + TIMEOUT_B;
		t->provisional = true;
		return;
	}
	ack_non2xx(t, r);
	if ((r->status == 401 || r->status == 407) && t->auth_tries < 2 && ours) {
		char auth[1024];
		make_auth(r, "INVITE", t->ruri, auth, sizeof auth);
		if (auth[0]) {
			send_invite(t, auth);
			return;
		}
	}
	trans_free(t);
	if (ours) {
		D.inv = NULL;
		logm("outgoing call failed: %d %s", r->status, r->reason);
		call_finish(status_reason(r->status), r->status);
	}
}

/* ---- messages ---- */
static struct {
	char id[48];
	int64_t at;
} recent_sent[8];
static int recent_next;

static void msg_status(const char *id, const char *status, const char *error)
{
	json_object *o = json_object_new_object();
	json_object_object_add(o, "t", json_object_new_string("msg.status"));
	json_object_object_add(o, "id", json_object_new_string(id));
	json_object_object_add(o, "status", json_object_new_string(status));
	if (error)
		json_object_object_add(o, "error", json_object_new_string(error));
	control_broadcast(o, false);
}

static void send_message(struct ctrans *t, const char *auth)
{
	rand_hex(t->branch, 8);
	struct sb b = { 0 };
	sb_printf(&b, "MESSAGE sip:%s@%s SIP/2.0\r\n", t->to, domain);
	via(&b, t->branch);
	sb_printf(&b, "Max-Forwards: 70\r\nFrom: <sip:%s@%s>;tag=%s\r\nTo: <sip:%s@%s>\r\nCall-ID: %s\r\nCSeq: %u MESSAGE\r\n",
	          cfg.sip_user, domain, t->ftag, t->to, domain, t->callid, t->cseq);
	if (auth && *auth)
		sb_printf(&b, "%s\r\n", auth);
	common_tail(&b, "text/plain;charset=UTF-8", t->body);
	trans_send(t, &b);
}

static bool valid_number(const char *s)
{
	if (!*s || strlen(s) > 32)
		return false;
	for (const char *p = s; *p; p++)
		if (!isdigit((unsigned char)*p) && !strchr("+*#", *p))
			return false;
	return true;
}

static void normalize_number(const char *in, char *out, size_t n)
{
	size_t o = 0;
	for (; *in && o + 1 < n; in++)
		if (isdigit((unsigned char)*in) || strchr("+*#", *in))
			out[o++] = *in;
	out[o] = 0;
}

int sip_message_send(const char *id, const char *to, const char *body)
{
	char num[64];
	normalize_number(to, num, sizeof num);
	if (!valid_number(num) || !*body || strlen(body) > 4000)
		return -1;
	struct ctrans *t = trans_new(K_MESSAGE);
	snprintf(t->ref, sizeof t->ref, "%s", id);
	snprintf(t->to, sizeof t->to, "%s", num);
	t->body = strdup(body);
	rand_hex(t->ftag, 8);
	char c[24];
	rand_hex(c, 10);
	snprintf(t->callid, sizeof t->callid, "%s@%s", c, local_ip);
	t->cseq = 1;
	send_message(t, NULL);
	logm("message %s -> %s (%zu bytes)", id, num, strlen(body));
	return 0;
}

static void on_message_response(struct ctrans *t, const struct sipmsg *r)
{
	if (r->status < 200)
		return;
	if ((r->status == 401 || r->status == 407) && t->auth_tries < 2) {
		char auth[1024], uri[160];
		snprintf(uri, sizeof uri, "sip:%s@%s", t->to, domain);
		make_auth(r, "MESSAGE", uri, auth, sizeof auth);
		if (auth[0]) {
			t->auth_tries++;
			t->cseq++;
			send_message(t, auth);
			return;
		}
	}
	if (r->status < 300) {
		msg_status(t->ref, "sent", NULL);
		snprintf(recent_sent[recent_next % 8].id, sizeof recent_sent[0].id, "%s", t->ref);
		recent_sent[recent_next++ % 8].at = now_ms();
	} else {
		char e[96];
		snprintf(e, sizeof e, "%d %s", r->status, r->reason);
		msg_status(t->ref, "failed", e);
	}
	trans_free(t);
}

static void incoming_message(const struct sipmsg *m)
{
	char uri[256], user[64], name[64];
	hdr_uri(sip_hdr(m, "From"), uri, sizeof uri);
	uri_user(uri, user, sizeof user);
	display_name(sip_hdr(m, "From"), name, sizeof name);
	const char *body = m->body ? m->body : "";
	/* A PBX that learns of a failed SMS send later reports it as "SMS not sent: <reason>" (protocol §8). */
	if (!strncmp(body, "SMS not sent:", 13) && !valid_number(user)) {
		int best = -1;
		for (int i = 0; i < 8; i++)
			if (recent_sent[i].id[0] && now_ms() - recent_sent[i].at < 300000 &&
			    (best < 0 || recent_sent[i].at > recent_sent[best].at))
				best = i;
		if (best >= 0) {
			const char *e = body + 13;
			while (*e == ' ')
				e++;
			msg_status(recent_sent[best].id, "failed", e);
			recent_sent[best].id[0] = 0;
			return;
		}
	}
	const char *from = user[0] ? user : name[0] ? name : "unknown";
	int64_t t = (int64_t)time(NULL);
	uint64_t seq = message_add(from, body, t);
	logm("message #%llu from %s (%zu bytes)", (unsigned long long)seq, from, strlen(body));
	json_object *o = message_json(seq);
	if (o) {
		json_object_object_add(o, "t", json_object_new_string("msg.incoming"));
		control_broadcast(o, false);
	}
	for (int i = 0; i < MAX_DEVICES; i++)
		/* Always push: a suspended app can keep a socket that looks alive. The app
		 * shows the alert once and syncs the message over its session. */
		if (devices[i].used && devices[i].push_alert[0])
			push_incoming_message(&devices[i], seq, from, body, t);
}

/* ---- incoming requests ---- */

static void incoming_invite(const struct sipmsg *m)
{
	const char *cid = sip_hdr(m, "Call-ID");
	char totag[64];
	bool in_dialog = sip_param(sip_hdr(m, "To"), "tag", totag, sizeof totag) == 0;
	if (in_dialog) {
		if (call.state == CALL_IDLE || strcmp(cid, D.callid)) {
			respond(m, 481, "Call/Transaction Does Not Exist", NULL, NULL, NULL, NULL);
			return;
		}
		/* re-INVITE: accept, follow a media change. Without an offer ours names the codec in use. */
		struct sdp offer;
		if (m->body_len && sdp_parse(m->body, &offer) == 0 && !choose_codec(&offer, D.codecs.pcmu)) {
			respond(m, 488, "Not Acceptable Here", NULL, NULL, NULL, NULL);
			return;
		}
		struct sb s = { 0 };
		D.sdp_ver++;
		sdp_body(&s);
		char contact[200];
		snprintf(contact, sizeof contact, "Contact: <sip:%s@%s:%d>\r\n", cfg.sip_user, local_host, local_port);
		respond(m, 200, "OK", NULL, contact, "application/sdp", s.p);
		free(s.p);
		return;
	}
	if (call.state != CALL_IDLE) {
		respond(m, 486, "Busy Here", "busy", NULL, NULL, NULL);
		return;
	}
	struct sdp s;
	if (!m->body_len || sdp_parse(m->body, &s) < 0 || (s.l16_pt < 0 && !s.pcmu)) {
		respond(m, 488, "Not Acceptable Here", "noaudio", NULL, NULL, NULL);
		return;
	}
	call_reset();
	if (media_call_start() < 0) {
		respond(m, 500, "Server Internal Error", "nomedia", NULL, NULL, NULL);
		return;
	}
	choose_codec(&s, false);
	call.state = CALL_IN_RINGING;
	call.outgoing = false;
	call.started = now_ms();
	uuid_v4(call.id);
	char uri[256], ltag[24];
	hdr_uri(sip_hdr(m, "From"), uri, sizeof uri);
	uri_user(uri, call.peer, sizeof call.peer);
	display_name(sip_hdr(m, "From"), call.name, sizeof call.name);
	if (!call.peer[0])
		snprintf(call.peer, sizeof call.peer, "%s", "anonymous");
	rand_hex(ltag, 8);
	snprintf(D.callid, sizeof D.callid, "%s", cid);
	snprintf(D.remote, sizeof D.remote, "%s", sip_hdr(m, "From"));
	snprintf(D.local, sizeof D.local, "%s;tag=%s", sip_hdr(m, "To"), ltag);
	hdr_uri(sip_hdr(m, "Contact"), D.target, sizeof D.target);
	snprintf(D.inv_cseq, sizeof D.inv_cseq, "%s", sip_hdr(m, "CSeq"));
	sip_param(sip_hdr(m, "Via"), "branch", D.inv_branch, sizeof D.inv_branch);
	D.lcseq = random_u32() & 0xffff;
	size_t vo = 0;
	for (int i = 0; i < m->nh; i++)
		if (!strcasecmp(compact(m->h[i].name), "Via"))
			vo += (size_t)snprintf(D.vias + vo, sizeof D.vias - vo, "Via: %s\r\n", m->h[i].value);
	D.ring_deadline = now_ms() + RING_FALLBACK_MS;
	respond_invite(100, "Trying", false);
	logm("incoming call %s from %s", call.id, call.peer);

	control_broadcast(control_incoming_msg(), true);
	for (int i = 0; i < MAX_DEVICES; i++)
		/* Always push: a suspended app cannot act on call.incoming, and the app
		 * ignores a push for a call it already reported. */
		if (devices[i].used && devices[i].push_voip[0]) {
			D.pushed[i] = true;
			push_incoming_call(&devices[i], call.id, call.peer, call.name);
		}
}

static void incoming_cancel(const struct sipmsg *m)
{
	respond(m, 200, "OK", NULL, NULL, NULL, NULL);
	if (call.state != CALL_IN_RINGING || strcmp(sip_hdr(m, "Call-ID"), D.callid))
		return;
	respond_invite(487, "Request Terminated", false);
	const char *reason = sip_hdr(m, "Reason");
	call_finish(reason && strstr(reason, "cause=200") ? "answered-elsewhere" : "cancelled", 0);
}

static void handle_request(struct sipmsg *m)
{
	char branch[64] = "";
	sip_param(sip_hdr(m, "Via"), "branch", branch, sizeof branch);
	if (!sip_hdr(m, "Call-ID") || !sip_hdr(m, "From") || !sip_hdr(m, "To") || !sip_hdr(m, "CSeq"))
		return;
	if (strcmp(m->method, "ACK") && cache_resend(branch, m->method))
		return;
	const char *cid = sip_hdr(m, "Call-ID");
	bool ours = call.state != CALL_IDLE && !strcmp(cid, D.callid);
	if (!strcmp(m->method, "INVITE")) {
		incoming_invite(m);
	} else if (!strcmp(m->method, "ACK")) {
		if (ours && D.ok) {
			free(D.ok);
			D.ok = NULL;
		}
	} else if (!strcmp(m->method, "CANCEL")) {
		incoming_cancel(m);
	} else if (!strcmp(m->method, "BYE")) {
		if (ours) {
			respond(m, 200, "OK", NULL, NULL, NULL, NULL);
			call_finish("remote", 0);
		} else {
			respond(m, 481, "Call/Transaction Does Not Exist", NULL, NULL, NULL, NULL);
		}
	} else if (!strcmp(m->method, "OPTIONS")) {
		respond(m, 200, "OK", "hedyopt",
		        "Allow: INVITE, ACK, CANCEL, BYE, OPTIONS, MESSAGE, NOTIFY, INFO\r\nAccept: application/sdp, text/plain\r\n",
		        NULL, NULL);
	} else if (!strcmp(m->method, "MESSAGE")) {
		respond(m, 200, "OK", "hedymsg", NULL, NULL, NULL);
		incoming_message(m);
	} else if (!strcmp(m->method, "NOTIFY") || !strcmp(m->method, "INFO") || !strcmp(m->method, "UPDATE")) {
		respond(m, 200, "OK", NULL, NULL, NULL, NULL);
	} else {
		respond(m, 405, "Method Not Allowed", "hedy", "Allow: INVITE, ACK, CANCEL, BYE, OPTIONS, MESSAGE, NOTIFY, INFO\r\n",
		        NULL, NULL);
	}
}

static void handle_response(struct sipmsg *r)
{
	char branch[64];
	if (sip_param(sip_hdr(r, "Via"), "branch", branch, sizeof branch) < 0 || strncmp(branch, "z9hG4bK", 7))
		return;
	const char *cseq = sip_hdr(r, "CSeq");
	const char *method = cseq ? strchr(cseq, ' ') : NULL;
	if (!method)
		return;
	method++;
	for (int i = 0; i < MAX_TRANS; i++) {
		struct ctrans *t = &trans[i];
		if (!t->used || strcmp(t->branch, branch + 7))
			continue;
		switch (t->kind) {
		case K_REGISTER:
			if (!strcmp(method, "REGISTER"))
				on_register_response(t, r);
			return;
		case K_INVITE:
			if (!strcmp(method, "INVITE"))
				on_invite_response(t, r);
			/* CANCEL responses share the branch: handled by the K_CANCEL entry */
			if (!strcmp(method, "INVITE"))
				return;
			break;
		case K_CANCEL:
			if (!strcmp(method, "CANCEL")) {
				if (r->status >= 200)
					trans_free(t);
				return;
			}
			break;
		case K_BYE:
			if (r->status >= 200)
				trans_free(t);
			return;
		case K_MESSAGE:
			on_message_response(t, r);
			return;
		}
	}
	if (r->status >= 200 && r->status < 300 && !strcmp(method, "INVITE")) {
		logm("stray 2xx to INVITE: ACK + BYE");
		ack_stray_2xx(r, true);
	}
}

static void on_sip(int fd, short rev, void *arg)
{
	(void)rev;
	(void)arg;
	for (int burst = 0; burst < 16; burst++) {
		char buf[8192];
		struct sockaddr_storage ss;
		socklen_t len = sizeof ss;
		ssize_t n = recvfrom(fd, buf, sizeof buf - 1, 0, (struct sockaddr *)&ss, &len);
		if (n <= 0)
			return;
		buf[n] = 0;
		if (!addr_same_host((struct sockaddr *)&ss, (struct sockaddr *)&srv)) {
			char a[64];
			addr_str((struct sockaddr *)&ss, a, sizeof a);
			dbg("SIP from %s ignored (not the PBX)", a);
			continue;
		}
		if (n < 16 || !memcmp(buf, "\r\n", 2))
			continue; /* keepalive */
		if (cfg.verbose > 1)
			dbg("SIP <<<\n%s", buf);
		struct sipmsg m;
		if (sip_parse(buf, (size_t)n, &m) < 0)
			continue;
		if (m.request)
			handle_request(&m);
		else
			handle_response(&m);
	}
}

/* ---- API for the control channel ---- */

const char *sip_dial(const char *id, const char *to)
{
	char num[64];
	normalize_number(to, num, sizeof num);
	if (!valid_number(num))
		return "failed";
	if (call.state != CALL_IDLE)
		return "busy";
	if (!registered)
		return "unreachable";
	call_reset();
	if (media_call_start() < 0)
		return "failed";
	call.state = CALL_OUT_DIALING;
	call.outgoing = true;
	call.started = now_ms();
	snprintf(call.id, sizeof call.id, "%s", id);
	snprintf(call.peer, sizeof call.peer, "%s", num);
	char c[24];
	rand_hex(c, 10);
	snprintf(D.callid, sizeof D.callid, "%s@%s", c, local_ip);
	offer_codecs();
	send_invite(NULL, NULL);
	logm("dialing %s (call %s)", num, id);
	return NULL;
}

int sip_answer(const char *id, const struct device *by)
{
	if (call.state != CALL_IN_RINGING || strcmp(id, call.id))
		return -1;
	respond_invite(200, "OK", true);
	call.state = CALL_CONNECTED;
	call.answered_by = by;
	media_pbx_enable(true);
	logm("call %s answered by %s", call.id, by ? by->name : "?");
	json_object *c = mk("call.connected", call.id);
	control_send_device(by, c, true);
	json_object_put(c);
	json_object *o = mk("call.ended", call.id);
	json_object_object_add(o, "reason", json_object_new_string("answered-elsewhere"));
	control_broadcast_except(o, by);
	return 0;
}

int sip_hangup(const char *id)
{
	if (call.state == CALL_IDLE || strcmp(id, call.id))
		return -1;
	switch (call.state) {
	case CALL_IN_RINGING:
		respond_invite(486, "Busy Here", false);
		call_finish("rejected", 0);
		break;
	case CALL_OUT_DIALING:
	case CALL_OUT_EARLY:
		if (D.inv) {
			if (D.inv->provisional)
				send_cancel(D.inv);
			else
				D.inv->cancel_on_prov = true;
		}
		call_finish("local", 0);
		break;
	case CALL_CONNECTED:
		send_bye();
		call_finish("local", 0);
		break;
	default:
		break;
	}
	return 0;
}

void sip_call_ack(const char *id)
{
	if (call.state == CALL_IN_RINGING && !strcmp(id, call.id) && !D.ringing_sent) {
		D.ringing_sent = true;
		respond_invite(180, "Ringing", false);
	}
}

int sip_init(void)
{
	if (parse_hostport(cfg.sip_server, srv_host, sizeof srv_host, &srv_port, 5060) < 0 ||
	    resolve_addr(srv_host, srv_port, SOCK_DGRAM, &srv, &srvlen) < 0) {
		logm("bad sip_server %s", cfg.sip_server);
		return -1;
	}
	snprintf(domain, sizeof domain, "%s", srv_host);
	if (local_ip_toward((struct sockaddr *)&srv, srvlen, local_ip, sizeof local_ip) < 0) {
		logm("cannot find a local address toward %s", cfg.sip_server);
		return -1;
	}
	snprintf(local_host, sizeof local_host, strchr(local_ip, ':') ? "[%s]" : "%s", local_ip);
	local_port = cfg.sip_port ? cfg.sip_port : 5070;
	sip_fd = open_udp(local_ip, local_port);
	if (sip_fd < 0) {
		logm("cannot bind SIP port %d: %s", local_port, strerror(errno));
		return -1;
	}
	char c[24];
	rand_hex(c, 10);
	snprintf(reg_callid, sizeof reg_callid, "%s@%s", c, local_ip);
	rand_hex(reg_tag, 8);
	reg_cseq = random_u32() & 0xffff;
	call_reset();
	loop_add(sip_fd, POLLIN, on_sip, NULL);
	logm("SIP: %s@%s via %s, local %s:%d", cfg.sip_user, domain, cfg.sip_server, local_ip, local_port);
	reg_next = now_ms();
	return 0;
}

/* A call whose app vanished (killed, out of coverage) must not hold the line. */
#define APP_MEDIA_TIMEOUT_MS 20000

static void call_watchdog(int64_t now)
{
	static enum call_state seen;
	static int64_t seen_at;
	if (call.state != seen) {
		seen = call.state;
		seen_at = now;
	}
	if (call.state != CALL_CONNECTED && call.state != CALL_OUT_DIALING && call.state != CALL_OUT_EARLY)
		return;
	int64_t last = media_last_app();
	if (last < seen_at)
		last = seen_at;
	if (last && now - last > APP_MEDIA_TIMEOUT_MS) {
		logm("call %s: no media from the app for %d s, hanging up", call.id, APP_MEDIA_TIMEOUT_MS / 1000);
		sip_hangup(call.id);
	}
}

void sip_tick(int64_t now)
{
	call_watchdog(now);
	if (!reg_in_flight && now >= reg_next) {
		reg_next = now + 30000;
		send_register(NULL);
	}
	for (int i = 0; i < MAX_TRANS; i++) {
		struct ctrans *t = &trans[i];
		if (!t->used)
			continue;
		if (now >= t->deadline) {
			switch (t->kind) {
			case K_REGISTER:
				logm("REGISTER timed out");
				reg_in_flight = false;
				set_registered(false);
				reg_next = now + 30000;
				break;
			case K_MESSAGE:
				msg_status(t->ref, "failed", "timeout");
				break;
			case K_INVITE:
				if (D.inv == t && call.state != CALL_CONNECTED) {
					D.inv = NULL;
					call_finish("failed", 408);
					if (t->provisional) {
						/* Release the PBX leg; keep the transaction to ACK its 487. */
						send_cancel(t);
						t->deadline = now + TIMEOUT_B;
						continue;
					}
				} else if (D.inv == t) {
					D.inv = NULL;
				}
				break;
			default:
				break;
			}
			trans_free(t);
			continue;
		}
		if (!t->provisional && now >= t->next) {
			send_to((struct sockaddr *)&srv, srvlen, t->pkt, t->len);
			t->interval = t->kind == K_INVITE ? t->interval * 2 : (t->interval * 2 > T2 ? T2 : t->interval * 2);
			t->next = now + t->interval;
		}
	}
	if (call.state == CALL_IN_RINGING && !D.ringing_sent && now >= D.ring_deadline) {
		D.ringing_sent = true;
		respond_invite(180, "Ringing", false);
	}
	if (D.ok && now >= D.ok_next) {
		if (now >= D.ok_deadline) {
			logm("no ACK for 200 OK: ending call");
			free(D.ok);
			D.ok = NULL;
			send_bye();
			call_finish("failed", 408);
		} else {
			send_to((struct sockaddr *)&srv, srvlen, D.ok, D.oklen);
			D.ok_interval = D.ok_interval * 2 > T2 ? T2 : D.ok_interval * 2;
			D.ok_next = now + D.ok_interval;
		}
	}
}

int64_t sip_next_deadline(void)
{
	int64_t d = reg_in_flight ? INT64_MAX : reg_next;
	for (int i = 0; i < MAX_TRANS; i++)
		if (trans[i].used) {
			if (trans[i].deadline < d)
				d = trans[i].deadline;
			if (!trans[i].provisional && trans[i].next < d)
				d = trans[i].next;
		}
	if (call.state == CALL_IN_RINGING && !D.ringing_sent && D.ring_deadline < d)
		d = D.ring_deadline;
	if (D.ok && D.ok_next < d)
		d = D.ok_next;
	return d;
}
