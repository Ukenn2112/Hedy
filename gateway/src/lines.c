/* hedy-gateway: the lines this device has to the internet.
 *
 * A line is an interface with a default route, in whatever routing table: a
 * router with two WANs, one with a SIM as well, or a box on the LAN that has a
 * SIM of its own. They are found by themselves and followed as they come and
 * go. None is the main one: each is tested all the time with a STUN Binding to
 * the media relay's server, and whoever needs a connection gets those that
 * work, the quickest first.
 *
 * Everything here may be called from any thread, except lines_init/lines_tick.
 */
#include "gw.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifdef __linux__
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <sys/ioctl.h>
#endif

#define PROBE_WAIT_MS 1000
#define PROBE_IDLE_MS 20000
#define PROBE_DEAD_MS 5000
#define PROBE_MISSES 3        /* in a row: the line is dead */
#define PENALTY_MS 60000      /* after a failed connection, even if probes are answered */
#define STAGGER_MS 300        /* before the next line is tried as well */
#define SILENT_MS 1000        /* a line that has not connected in this time while another one did */
#define RESOLVER_MS 600       /* before asking public servers over every line */
#define MAX_ADDRS 6

struct line {
	bool present;
	char name[64];
	char dev[IF_NAMESIZE];   /* sockets are bound to it, unless "" */
	struct in_addr addr;
	bool by_source;          /* its route is chosen by our source address */
	/* health */
	int fd;
	uint8_t tag[8];          /* begins the transaction ids of its probes */
	bool known, ok;
	int misses;
	bool waiting;
	int64_t last_probe, last_ok, penalty;
	int rtt;
};

static struct {
	pthread_mutex_t mu;
	struct line line[MAX_LINES];
	struct sockaddr_in target;
	bool have_target;
	int nl;                  /* route changes */
	int64_t scan_at;
	bool busy;
} L = { .mu = PTHREAD_MUTEX_INITIALIZER, .nl = -1 };

/* ---- finding them ---- */

struct found {
	char name[64], dev[IF_NAMESIZE];
	struct in_addr addr;
	bool by_source;
};

static bool configured(const char *dev)
{
	if (!cfg.lines[0])
		return true;
	char s[sizeof cfg.lines], *save = NULL;
	snprintf(s, sizeof s, "%s", cfg.lines);
	for (char *t = strtok_r(s, ", ", &save); t; t = strtok_r(NULL, ", ", &save))
		if (!strcmp(t, dev))
			return true;
	return false;
}

#ifdef __linux__
/* A tunnel runs over one of the lines: it is none of its own, unless named. */
static bool tunnel(const char *dev)
{
	char p[80], *s;
	snprintf(p, sizeof p, "/sys/class/net/%s/tun_flags", dev);
	if (access(p, F_OK) == 0)
		return true;
	snprintf(p, sizeof p, "/sys/class/net/%s/uevent", dev);
	s = read_file(p, NULL);
	bool yes = s && strstr(s, "DEVTYPE=wireguard");
	free(s);
	return yes;
}

static void found_add(struct found *f, int *n, int ifindex, struct in_addr src, unsigned table)
{
	struct found x = { 0 };
	if (!if_indextoname((unsigned)ifindex, x.dev) || !strcmp(x.dev, "lo") || !configured(x.dev) ||
	    (!cfg.lines[0] && tunnel(x.dev)))
		return;
	int fd = socket(AF_INET, SOCK_DGRAM, 0);
	struct ifreq r = { 0 };
	snprintf(r.ifr_name, sizeof r.ifr_name, "%s", x.dev);
	if (fd >= 0) {
		if (ioctl(fd, SIOCGIFADDR, &r) == 0)
			x.addr = ((struct sockaddr_in *)&r.ifr_addr)->sin_addr;
		close(fd);
	}
	if (src.s_addr)
		x.addr = src;
	if (!x.addr.s_addr)
		return;
	x.by_source = table != RT_TABLE_MAIN && table != RT_TABLE_DEFAULT;
	snprintf(x.name, sizeof x.name, "%s", x.dev);
	for (int i = 0; i < *n; i++)
		if (!strcmp(f[i].dev, x.dev)) { /* one per interface; the plain route is better than a special one */
			if (f[i].by_source && !x.by_source)
				f[i] = x;
			return;
		}
	if (*n < MAX_LINES)
		f[(*n)++] = x;
}

static int find_routes(struct found *f)
{
	int n = 0, fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
	if (fd < 0)
		return 0;
	struct timeval tv = { .tv_sec = 1 };
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
	struct {
		struct nlmsghdr h;
		struct rtmsg r;
	} req = { .h = { .nlmsg_len = NLMSG_LENGTH(sizeof(struct rtmsg)), .nlmsg_type = RTM_GETROUTE, .nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP },
	          .r = { .rtm_family = AF_INET } };
	bool done = send(fd, &req, req.h.nlmsg_len, 0) < 0;
	static _Alignas(struct nlmsghdr) char buf[32768]; /* event loop only */
	while (!done) {
		ssize_t got = recv(fd, buf, sizeof buf, 0);
		if (got <= 0)
			break;
		int left = (int)got;
		for (struct nlmsghdr *h = (struct nlmsghdr *)buf; NLMSG_OK(h, (unsigned)left); h = NLMSG_NEXT(h, left)) {
			if (h->nlmsg_type == NLMSG_DONE || h->nlmsg_type == NLMSG_ERROR) {
				done = true;
				break;
			}
			struct rtmsg *r = NLMSG_DATA(h);
			if (h->nlmsg_type != RTM_NEWROUTE || r->rtm_dst_len || r->rtm_type != RTN_UNICAST || (r->rtm_flags & (RTNH_F_DEAD | RTNH_F_LINKDOWN)))
				continue;
			unsigned table = r->rtm_table;
			int oif = 0, al = (int)RTM_PAYLOAD(h), ml = 0;
			struct in_addr src = { 0 };
			struct rtnexthop *multi = NULL;
			for (struct rtattr *a = RTM_RTA(r); RTA_OK(a, al); a = RTA_NEXT(a, al)) {
				if (a->rta_type == RTA_OIF)
					memcpy(&oif, RTA_DATA(a), sizeof oif);
				else if (a->rta_type == RTA_PREFSRC)
					memcpy(&src, RTA_DATA(a), sizeof src);
				else if (a->rta_type == RTA_TABLE)
					memcpy(&table, RTA_DATA(a), sizeof table);
				else if (a->rta_type == RTA_MULTIPATH)
					multi = RTA_DATA(a), ml = (int)RTA_PAYLOAD(a);
			}
			if (oif)
				found_add(f, &n, oif, src, table);
			for (; multi && ml >= (int)sizeof *multi && RTNH_OK(multi, ml); ml -= NLMSG_ALIGN(multi->rtnh_len), multi = RTNH_NEXT(multi))
				if (!(multi->rtnh_flags & (RTNH_F_DEAD | RTNH_F_LINKDOWN)))
					found_add(f, &n, multi->rtnh_ifindex, src, table);
		}
	}
	close(fd);
	return n;
}
#else
static int find_routes(struct found *f)
{
	(void)f;
	(void)configured;
	return 0;
}
#endif

static int find_lines(struct found *f)
{
	int n = find_routes(f);
	char s[sizeof cfg.lines], *save = NULL;
	snprintf(s, sizeof s, "%s", cfg.lines);
	for (char *t = strtok_r(s, ", ", &save); t && n < MAX_LINES; t = strtok_r(NULL, ", ", &save)) {
		struct found x = { .by_source = true };
		if (inet_pton(AF_INET, t, &x.addr) != 1)
			continue;
		snprintf(x.name, sizeof x.name, "%s", t);
		for (int i = 0; i < n; i++)
			if (!strcmp(f[i].name, x.name))
				snprintf(x.name, sizeof x.name, "%.50s#%d", t, i + 1);
		f[n++] = x;
	}
	if (!n) {
		memset(&f[0], 0, sizeof f[0]);
		snprintf(f[0].name, sizeof f[0].name, "the default route");
		n = 1;
	}
	return n;
}

static void line_reset(struct line *l)
{
	if (l->fd >= 0) {
		loop_del(l->fd);
		close(l->fd);
	}
	memset(l, 0, sizeof *l);
	l->fd = -1;
}

static void scan(void)
{
	struct found f[MAX_LINES];
	int n = find_lines(f);
	bool seen[MAX_LINES] = { 0 };
	pthread_mutex_lock(&L.mu);
	for (int i = 0; i < n; i++) {
		int at = -1;
		for (int k = 0; k < MAX_LINES && at < 0; k++)
			if (L.line[k].name[0] && !strcmp(L.line[k].name, f[i].name))
				at = k;
		for (int k = 0; k < MAX_LINES && at < 0; k++)
			if (!L.line[k].name[0])
				at = k;
		for (int k = 0; k < MAX_LINES && at < 0; k++) { /* forget one that is gone */
			bool wanted = false;
			for (int j = 0; j < n; j++)
				wanted = wanted || !strcmp(L.line[k].name, f[j].name);
			if (!L.line[k].present && !wanted)
				at = k;
		}
		if (at < 0)
			continue;
		struct line *l = &L.line[at];
		if (!l->present || strcmp(l->name, f[i].name) || l->by_source != f[i].by_source ||
		    (l->by_source && l->addr.s_addr != f[i].addr.s_addr)) {
			line_reset(l);
			l->present = true;
			random_bytes(l->tag, sizeof l->tag);
			memcpy(l->name, f[i].name, sizeof l->name);
			memcpy(l->dev, f[i].dev, sizeof l->dev);
			l->by_source = f[i].by_source;
			logm("line %s: found", l->name);
		}
		l->addr = f[i].addr;
		seen[at] = true;
	}
	for (int k = 0; k < MAX_LINES; k++)
		if (L.line[k].present && !seen[k]) {
			logm("line %s: gone", L.line[k].name);
			char name[sizeof L.line[k].name];
			memcpy(name, L.line[k].name, sizeof name);
			line_reset(&L.line[k]); /* the name keeps its number for when it comes back */
			memcpy(L.line[k].name, name, sizeof name);
		}
	pthread_mutex_unlock(&L.mu);
}

static void on_routes(int fd, short rev, void *arg)
{
	(void)rev;
	(void)arg;
	char buf[4096];
	while (recv(fd, buf, sizeof buf, 0) > 0)
		;
	if (!L.scan_at || L.scan_at > now_ms() + 200)
		L.scan_at = now_ms() + 200; /* changes come in bursts */
}

/* ---- using them ---- */

static int bind_line(const struct line *l, int fd)
{
	bool source = l->by_source;
#ifdef SO_BINDTODEVICE
	if (l->dev[0] && setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, l->dev, (socklen_t)strlen(l->dev) + 1) < 0) {
		if (errno != EPERM)
			return -1;
		source = true;
	}
#endif
	if (!source)
		return 0;
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_addr = l->addr };
	return bind(fd, (struct sockaddr *)&a, sizeof a);
}

int line_bind(int i, int fd)
{
	pthread_mutex_lock(&L.mu);
	struct line l = L.line[i];
	pthread_mutex_unlock(&L.mu);
	if (!l.present) {
		errno = ENODEV;
		return -1;
	}
	return bind_line(&l, fd);
}

void line_name(int i, char *out, size_t n)
{
	pthread_mutex_lock(&L.mu);
	snprintf(out, n, "%s", i >= 0 && i < MAX_LINES ? L.line[i].name : "?");
	pthread_mutex_unlock(&L.mu);
}

static int rank(const struct line *l, int64_t now)
{
	if (l->known && !l->ok)
		return 3;
	if (now < l->penalty)
		return 2;
	return l->known && !l->misses ? 0 : 1; /* a probe without an answer casts a doubt */
}

int lines_pick(int out[MAX_LINES])
{
	int n = 0;
	int64_t now = now_ms();
	pthread_mutex_lock(&L.mu);
	for (int i = 0; i < MAX_LINES; i++) {
		if (!L.line[i].present)
			continue;
		int at = n++;
		for (; at > 0; at--) {
			const struct line *a = &L.line[out[at - 1]], *b = &L.line[i];
			int ra = rank(a, now), rb = rank(b, now);
			if (ra < rb || (ra == rb && a->rtt <= b->rtt))
				break;
			out[at] = out[at - 1];
		}
		out[at] = i;
	}
	pthread_mutex_unlock(&L.mu);
	return n;
}

bool line_ok(int i)
{
	pthread_mutex_lock(&L.mu);
	bool ok = i >= 0 && i < MAX_LINES && L.line[i].present && rank(&L.line[i], now_ms()) < 2;
	pthread_mutex_unlock(&L.mu);
	return ok;
}

/* Is another line so much better than this one that it is worth moving to? */
bool line_beaten(int i)
{
	int order[MAX_LINES];
	if (!lines_pick(order) || order[0] == i)
		return false;
	int64_t now = now_ms();
	pthread_mutex_lock(&L.mu);
	const struct line *best = &L.line[order[0]], *l = &L.line[i];
	bool beaten = rank(best, now) == 0 && (!l->present || rank(l, now) >= 2 || best->rtt * 2 + 5 < l->rtt);
	pthread_mutex_unlock(&L.mu);
	return beaten;
}

/* A connection over it has failed: the others go first for a while. */
void line_failed(int i)
{
	if (i < 0 || i >= MAX_LINES)
		return;
	pthread_mutex_lock(&L.mu);
	L.line[i].penalty = now_ms() + PENALTY_MS;
	if (!L.line[i].waiting)
		L.line[i].last_probe = 0; /* now */
	pthread_mutex_unlock(&L.mu);
}

json_object *lines_json(void)
{
	json_object *a = json_object_new_array();
	pthread_mutex_lock(&L.mu);
	for (int i = 0; i < MAX_LINES; i++) {
		if (!L.line[i].present)
			continue;
		json_object *o = json_object_new_object();
		json_object_object_add(o, "name", json_object_new_string(L.line[i].name));
		if (L.line[i].known)
			json_object_object_add(o, "ok", json_object_new_boolean(L.line[i].ok));
		json_object_array_add(a, o);
	}
	pthread_mutex_unlock(&L.mu);
	return a;
}

/* ---- health (event loop) ---- */

static void on_probe(int fd, short rev, void *arg)
{
	(void)rev;
	int i = (int)(intptr_t)arg;
	uint8_t p[600];
	ssize_t n;
	while ((n = recv(fd, p, sizeof p, 0)) >= 0) {
		int64_t now = now_ms();
		bool back = false;
		pthread_mutex_lock(&L.mu);
		struct line *l = &L.line[i];
		if (n >= 20 && l->fd == fd && p[0] == 0x01 && p[1] == 0x01 && !memcmp(p + 8, l->tag, 8)) {
			uint32_t sent = (uint32_t)p[16] << 24 | (uint32_t)p[17] << 16 | (uint32_t)p[18] << 8 | p[19];
			int rtt = (int)((uint32_t)now - sent);
			if (!l->known || !l->ok) {
				logm("line %s: reaches the internet (%d ms)", l->name, rtt);
				l->rtt = rtt;
				l->penalty = 0;
				back = true;
			}
			l->rtt = (l->rtt * 7 + rtt + 4) / 8;
			l->known = l->ok = true;
			l->misses = 0;
			l->waiting = false;
			l->last_ok = now;
		}
		pthread_mutex_unlock(&L.mu);
		if (back)
			relay_retry();
	}
}

static void probe(int i, int64_t now)
{
	struct line *l = &L.line[i];
	if (l->fd < 0 || l->misses >= PROBE_MISSES) { /* its interface may be a new one of the same name */
		if (l->fd >= 0) {
			loop_del(l->fd);
			close(l->fd);
		}
		l->fd = socket(AF_INET, SOCK_DGRAM, 0);
		if (l->fd >= 0 && bind_line(l, l->fd) < 0) {
			close(l->fd);
			l->fd = -1;
		}
		if (l->fd >= 0) {
			set_nonblock(l->fd);
			loop_add(l->fd, POLLIN, on_probe, (void *)(intptr_t)i);
		}
	}
	uint8_t p[20] = { 0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42 };
	memcpy(p + 8, l->tag, 8);
	p[16] = (uint8_t)(now >> 24);
	p[17] = (uint8_t)(now >> 16);
	p[18] = (uint8_t)(now >> 8);
	p[19] = (uint8_t)now;
	if (l->fd >= 0)
		sendto(l->fd, p, sizeof p, 0, (struct sockaddr *)&L.target, sizeof L.target);
	l->waiting = true;
	l->last_probe = now;
}

static int64_t probe_due(const struct line *l)
{
	if (l->waiting)
		return l->last_probe + PROBE_WAIT_MS;
	if (!l->last_probe || l->misses)
		return l->misses > 10 ? l->last_probe + PROBE_DEAD_MS : l->last_probe;
	return l->last_probe + (L.busy ? PROBE_WAIT_MS : PROBE_IDLE_MS);
}

void lines_target(const struct sockaddr_in *a)
{
	pthread_mutex_lock(&L.mu);
	L.target = *a;
	L.have_target = true;
	pthread_mutex_unlock(&L.mu);
}

void lines_tick(int64_t now)
{
	L.busy = call.state != CALL_IDLE || control_relay_active();
	if (now >= L.scan_at) {
		L.scan_at = now + (L.nl >= 0 ? 60000 : 3600000);
		scan();
	}
	bool died[MAX_LINES] = { 0 };
	pthread_mutex_lock(&L.mu);
	for (int i = 0; i < MAX_LINES && L.have_target; i++) {
		struct line *l = &L.line[i];
		if (!l->present || now < probe_due(l))
			continue;
		if (l->waiting) {
			l->waiting = false;
			if (++l->misses == PROBE_MISSES) {
				if (l->ok)
					logm("line %s: does not reach the internet any more", l->name);
				l->known = true;
				l->ok = false;
				died[i] = true;
			}
			if (now < probe_due(l))
				continue;
		}
		probe(i, now);
	}
	pthread_mutex_unlock(&L.mu);
	for (int i = 0; i < MAX_LINES; i++)
		if (died[i])
			relay_check(i);
}

int64_t lines_next_deadline(void)
{
	int64_t d = L.scan_at;
	pthread_mutex_lock(&L.mu);
	for (int i = 0; i < MAX_LINES && L.have_target; i++)
		if (L.line[i].present && probe_due(&L.line[i]) < d)
			d = probe_due(&L.line[i]);
	pthread_mutex_unlock(&L.mu);
	return d;
}

void lines_init(void)
{
	for (int i = 0; i < MAX_LINES; i++)
		L.line[i].fd = -1;
#ifdef __linux__
	struct sockaddr_nl a = { .nl_family = AF_NETLINK, .nl_groups = RTMGRP_IPV4_ROUTE | RTMGRP_LINK | RTMGRP_IPV4_IFADDR };
	L.nl = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
	if (L.nl >= 0 && bind(L.nl, (struct sockaddr *)&a, sizeof a) == 0) {
		set_nonblock(L.nl);
		loop_add(L.nl, POLLIN, on_routes, NULL);
	} else if (L.nl >= 0) {
		close(L.nl);
		L.nl = -1;
	}
#else
	(void)on_routes;
#endif
	scan();
	L.scan_at = now_ms() + 60000;
}

/* ---- names ---- */

#ifdef __linux__
#define LOOKUP_CLOCK CLOCK_MONOTONIC /* the time of day may jump */
#else
#define LOOKUP_CLOCK CLOCK_REALTIME
#endif

struct addrs {
	int n;
	struct sockaddr_storage a[MAX_ADDRS];
	socklen_t len[MAX_ADDRS];
};

struct lookup { /* shared with a resolver that may hang */
	pthread_mutex_t mu;
	pthread_cond_t cv;
	int refs;
	bool done;
	char host[128];
	struct addrs r;
};

static void lookup_release(struct lookup *q)
{
	pthread_mutex_lock(&q->mu);
	bool last = --q->refs == 0;
	pthread_mutex_unlock(&q->mu);
	if (last)
		free(q);
}

static void *lookup_thread(void *arg)
{
	struct lookup *q = arg;
	struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM }, *res = NULL;
	struct addrs r = { 0 };
	if (getaddrinfo(q->host, NULL, &hints, &res) == 0) {
		for (struct addrinfo *ai = res; ai && r.n < MAX_ADDRS; ai = ai->ai_next) {
			memcpy(&r.a[r.n], ai->ai_addr, ai->ai_addrlen);
			r.len[r.n++] = ai->ai_addrlen;
		}
		freeaddrinfo(res);
	}
	pthread_mutex_lock(&q->mu);
	q->r = r;
	q->done = true;
	pthread_cond_signal(&q->cv);
	pthread_mutex_unlock(&q->mu);
	lookup_release(q);
	return NULL;
}

static bool lookup_wait(struct lookup *q, int ms, struct addrs *out)
{
	struct timespec t;
	clock_gettime(LOOKUP_CLOCK, &t);
	t.tv_sec += ms / 1000;
	t.tv_nsec += (ms % 1000) * 1000000L;
	if (t.tv_nsec >= 1000000000L) {
		t.tv_sec++;
		t.tv_nsec -= 1000000000L;
	}
	pthread_mutex_lock(&q->mu);
	while (!q->done && pthread_cond_timedwait(&q->cv, &q->mu, &t) == 0)
		;
	bool ok = q->done && q->r.n;
	if (ok)
		*out = q->r;
	pthread_mutex_unlock(&q->mu);
	return ok;
}

/* The system's resolver may depend on the line that has just died: asks public
 * servers over every line. */
static bool ask_directly(const char *host, int ms, struct addrs *out)
{
	static const char *servers[2] = { "1.1.1.1", "8.8.8.8" };
	uint8_t q[300] = { 0 }, *p = q + 12;
	random_bytes(q, 2);
	q[2] = 1; /* recursion desired */
	q[5] = 1;
	if (strlen(host) > 200)
		return false;
	for (const char *s = host; *s;) {
		size_t l = strcspn(s, ".");
		if (!l || l > 63)
			return false;
		*p++ = (uint8_t)l;
		memcpy(p, s, l);
		p += l;
		s += l + (s[l] == '.');
	}
	*p++ = 0;
	*p++ = 0;
	*p++ = 1; /* A */
	*p++ = 0;
	*p++ = 1; /* IN */
	size_t ql = (size_t)(p - q);
	int order[MAX_LINES], n = lines_pick(order);
	struct pollfd fds[MAX_LINES];
	for (int i = 0; i < n; i++) {
		fds[i] = (struct pollfd){ .fd = socket(AF_INET, SOCK_DGRAM, 0), .events = POLLIN };
		if (fds[i].fd >= 0 && line_bind(order[i], fds[i].fd) < 0) {
			close(fds[i].fd);
			fds[i].fd = -1;
		}
		if (fds[i].fd >= 0)
			set_nonblock(fds[i].fd);
	}
	out->n = 0;
	int64_t end = now_ms() + ms, resend = 0;
	while (!out->n) {
		int64_t now = now_ms();
		if (now >= end)
			break;
		if (now >= resend) {
			resend = now + 800;
			for (int i = 0; i < n; i++)
				for (int s = 0; s < 2 && fds[i].fd >= 0; s++) {
					struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(53) };
					inet_pton(AF_INET, servers[s], &a.sin_addr);
					sendto(fds[i].fd, q, ql, 0, (struct sockaddr *)&a, sizeof a);
				}
		}
		int64_t until = resend < end ? resend : end;
		if (poll(fds, (nfds_t)n, (int)(until - now)) <= 0)
			continue;
		for (int i = 0; i < n && !out->n; i++) {
			uint8_t r[1500];
			struct sockaddr_in from = { 0 };
			socklen_t fl = sizeof from;
			ssize_t got = fds[i].fd >= 0 && fds[i].revents ? recvfrom(fds[i].fd, r, sizeof r, 0, (struct sockaddr *)&from, &fl) : -1;
			if (got < (ssize_t)ql || from.sin_port != htons(53) || memcmp(r, q, 2) || !(r[2] & 0x80) || memcmp(r + 12, q + 12, ql - 12))
				continue;
			size_t at = ql, len = (size_t)got;
			for (int k = r[6] << 8 | r[7]; k > 0 && at < len; k--) {
				while (at < len && r[at] && r[at] < 0xC0)
					at += r[at] + 1u;
				at += at < len && r[at] ? 2 : 1;
				if (at + 10 > len)
					break;
				unsigned type = (unsigned)(r[at] << 8 | r[at + 1]), dl = (unsigned)(r[at + 8] << 8 | r[at + 9]);
				at += 10;
				if (type == 1 && dl == 4 && at + 4 <= len && out->n < MAX_ADDRS) {
					struct sockaddr_in a = { .sin_family = AF_INET };
					memcpy(&a.sin_addr, r + at, 4);
					memcpy(&out->a[out->n], &a, sizeof a);
					out->len[out->n++] = sizeof a;
				}
				at += dl;
			}
		}
	}
	for (int i = 0; i < n; i++)
		if (fds[i].fd >= 0)
			close(fds[i].fd);
	return out->n > 0;
}

static bool resolve(const char *host, int timeout_ms, struct addrs *out)
{
	struct sockaddr_in lit = { .sin_family = AF_INET };
	if (inet_pton(AF_INET, host, &lit.sin_addr) == 1) {
		memcpy(&out->a[0], &lit, sizeof lit);
		out->len[0] = sizeof lit;
		out->n = 1;
		return true;
	}
	struct lookup *q = calloc(1, sizeof *q);
	if (!q)
		return false;
	pthread_mutex_init(&q->mu, NULL);
	pthread_condattr_t ca;
	pthread_condattr_init(&ca);
#ifdef __linux__
	pthread_condattr_setclock(&ca, LOOKUP_CLOCK);
#endif
	pthread_cond_init(&q->cv, &ca);
	pthread_condattr_destroy(&ca);
	q->refs = 2;
	snprintf(q->host, sizeof q->host, "%s", host);
	if (!start_thread(lookup_thread, q)) {
		free(q);
		return ask_directly(host, timeout_ms, out);
	}
	int first = timeout_ms < RESOLVER_MS ? timeout_ms : RESOLVER_MS;
	bool ok = lookup_wait(q, first, out) || ask_directly(host, timeout_ms > 3000 ? 3000 : timeout_ms, out) ||
	          lookup_wait(q, timeout_ms > first ? timeout_ms - first : 1, out);
	lookup_release(q);
	return ok;
}

int line_resolve4(const char *host, struct in_addr *out)
{
	struct addrs r;
	if (!resolve(host, 5000, &r))
		return -1;
	for (int i = 0; i < r.n; i++)
		if (r.a[i].ss_family == AF_INET) {
			*out = ((struct sockaddr_in *)&r.a[i])->sin_addr;
			return 0;
		}
	return -1;
}

/* ---- connecting ---- */

static bool is_private(const struct sockaddr_storage *ss)
{
	if (ss->ss_family != AF_INET)
		return true; /* cannot tell */
	uint32_t a = ntohl(((const struct sockaddr_in *)ss)->sin_addr.s_addr);
	return a >> 24 == 0 || a >> 24 == 10 || a >> 24 == 127 || a >> 20 == 0xAC1 || a >> 16 == 0xC0A8 || a >> 16 == 0xA9FE ||
	       a >> 22 == 0x191 || a >> 28 >= 0xE;
}

struct attempt {
	int fd, line, next;
	bool bound;
	int64_t since;
};

/* Goes on to the next address that this line can use. */
static bool attempt_next(struct attempt *t, const struct addrs *r, int port, bool public_only)
{
	while (t->next < r->n) {
		struct sockaddr_storage a = r->a[t->next];
		socklen_t len = r->len[t->next++];
		if ((t->bound && a.ss_family != AF_INET) || (public_only && is_private(&a)))
			continue;
		if (a.ss_family == AF_INET)
			((struct sockaddr_in *)&a)->sin_port = htons((uint16_t)port);
		else
			((struct sockaddr_in6 *)&a)->sin6_port = htons((uint16_t)port);
		t->fd = socket(a.ss_family, SOCK_STREAM, 0);
		if (t->fd < 0)
			continue;
		fcntl(t->fd, F_SETFD, FD_CLOEXEC);
		set_nonblock(t->fd);
		if (line_bind(t->line, t->fd) == 0 && (connect(t->fd, (struct sockaddr *)&a, len) == 0 || errno == EINPROGRESS))
			return true;
		close(t->fd);
		t->fd = -1;
	}
	return false;
}

/* TCP over the best line that is not in *tried; the next ones join in if it does
 * not connect at once, and the first to connect wins. The socket is non-blocking. */
int line_connect(const char *host, int port, int timeout_ms, bool public_only, unsigned *tried, int *line)
{
	int64_t end = now_ms() + timeout_ms;
	int order[MAX_LINES], n = 0, all = lines_pick(order);
	for (int i = 0; i < all; i++)
		if (!(*tried & 1u << order[i]))
			order[n++] = order[i];
	struct addrs r;
	if (!n || !resolve(host, timeout_ms, &r))
		return -1;
	struct attempt t[MAX_LINES];
	int started = 0, winner = -1;
	int64_t next = 0;
	while (winner < 0) {
		int64_t now = now_ms();
		int active = 0;
		for (int i = 0; i < started; i++)
			active += t[i].fd >= 0;
		if (now >= end || (!active && started == n))
			break;
		if (started < n && (!active || now >= next)) {
			struct attempt *a = &t[started++];
			*a = (struct attempt){ .fd = -1, .line = order[started - 1], .since = now };
			pthread_mutex_lock(&L.mu);
			a->bound = L.line[a->line].dev[0] || L.line[a->line].by_source;
			pthread_mutex_unlock(&L.mu);
			if (!attempt_next(a, &r, port, public_only))
				*tried |= 1u << a->line;
			next = now + STAGGER_MS;
			continue;
		}
		struct pollfd p[MAX_LINES];
		for (int i = 0; i < started; i++)
			p[i] = (struct pollfd){ .fd = t[i].fd, .events = POLLOUT };
		int64_t until = started < n && next < end ? next : end;
		if (poll(p, (nfds_t)started, (int)(until - now)) <= 0)
			continue;
		for (int i = 0; i < started && winner < 0; i++) {
			if (t[i].fd < 0 || !p[i].revents)
				continue;
			int err = 0;
			socklen_t el = sizeof err;
			if (getsockopt(t[i].fd, SOL_SOCKET, SO_ERROR, &err, &el) == 0 && !err) {
				winner = i;
				break;
			}
			close(t[i].fd);
			t[i].fd = -1;
			if (!attempt_next(&t[i], &r, port, public_only))
				*tried |= 1u << t[i].line;
		}
	}
	int fd = -1;
	for (int i = 0; i < started; i++) {
		if (i == winner) {
			fd = t[i].fd;
			*line = t[i].line;
			continue;
		}
		if (winner >= 0 && now_ms() - t[i].since > SILENT_MS)
			line_failed(t[i].line);
		if (t[i].fd >= 0)
			close(t[i].fd);
	}
	return fd;
}
