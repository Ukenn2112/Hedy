/* hedy-gateway: the assistant's second way to its model.
 *
 * The assistant (protocol §9) reaches its model over its own computer's line.
 * When that fails in the middle of a call, it connects here instead, and the
 * bytes go on to the host it has named, over whichever line works. They are the
 * assistant's own TLS session: nothing is read or changed here. Only the computer
 * that the assistant is connected from may use it, and for that host alone.
 */
#include "gw.h"

#include <errno.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAX_FORWARDS 4
#define IDLE_MS 60000 /* the model streams all the time */

static char target[128]; /* set by the event loop; a connection has its own copy */
static int target_port;
static atomic_int active;

struct half {
	int from, to;
	size_t n, off;
	unsigned long long total;
	uint8_t buf[8192]; /* small: audio must not queue up behind a slow line */
};

/* false: this direction is finished, or broken */
static bool half_step(struct half *h, short from_ev, short to_ev)
{
	if (!h->n && (from_ev & (POLLIN | POLLHUP | POLLERR))) {
		ssize_t r = recv(h->from, h->buf, sizeof h->buf, 0);
		if (r == 0 || (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR))
			return false;
		h->n = r > 0 ? (size_t)r : 0;
		h->off = 0;
		h->total += h->n;
		to_ev |= POLLOUT;
	}
	if (h->n && (to_ev & (POLLOUT | POLLHUP | POLLERR))) {
		ssize_t w = send(h->to, h->buf + h->off, h->n, 0);
		if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
			return false;
		if (w > 0) {
			h->off += (size_t)w;
			h->n -= (size_t)w;
		}
	}
	return true;
}

struct job {
	int fd, port;
	bool local; /* from this device itself: it could reach private addresses anyway */
	char host[128];
};

static void *forward_thread(void *arg)
{
	struct job *j = arg;
	int in = j->fd, one = 1, room = 32768, line = -1;
	unsigned tried = 0;
	int out = line_connect(j->host, j->port, 8000, !j->local, &tried, &line);
	struct half *h = calloc(2, sizeof *h);
	int64_t since = now_ms();
	if (out < 0 || !h) {
		logm("forward: cannot connect to %s", j->host);
	} else {
		char name[64];
		line_name(line, name, sizeof name);
		logm("forward: the assistant reaches %s over %s", j->host, name);
		setsockopt(in, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
		setsockopt(out, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
		setsockopt(out, SOL_SOCKET, SO_SNDBUF, &room, sizeof room);
		set_nonblock(in);
		set_nonblock(out);
		h[0].from = h[1].to = in;
		h[0].to = h[1].from = out;
		int64_t moved = now_ms();
		unsigned long long total = 0;
		for (;;) {
			struct pollfd p[2] = { { .fd = in }, { .fd = out } };
			p[0].events = (short)((h[0].n ? 0 : POLLIN) | (h[1].n ? POLLOUT : 0));
			p[1].events = (short)((h[1].n ? 0 : POLLIN) | (h[0].n ? POLLOUT : 0));
			int rc = poll(p, 2, 1000);
			if ((rc < 0 && errno != EINTR) || now_ms() - moved > IDLE_MS)
				break;
			if (rc <= 0)
				continue;
			/* gone, while what it sent before cannot be passed on: poll would report that for ever */
			if (((p[0].revents & (POLLERR | POLLHUP)) && h[0].n) || ((p[1].revents & (POLLERR | POLLHUP)) && h[1].n))
				break;
			if (!half_step(&h[0], p[0].revents, p[1].revents) || !half_step(&h[1], p[1].revents, p[0].revents))
				break;
			if (h[0].total + h[1].total != total) {
				total = h[0].total + h[1].total;
				moved = now_ms();
			}
		}
		logm("forward: closed after %lld s, about %llu KB out and %llu KB in", (long long)(now_ms() - since) / 1000,
		     h[0].total / 1024, h[1].total / 1024);
	}
	free(h);
	free(j);
	if (out >= 0)
		close(out);
	close(in);
	atomic_fetch_sub(&active, 1);
	return NULL;
}

static void on_forward(int fd, short rev, void *arg)
{
	(void)rev;
	(void)arg;
	struct sockaddr_storage ss;
	socklen_t len = sizeof ss;
	int c = accept(fd, (struct sockaddr *)&ss, &len);
	if (c < 0)
		return;
	if (!control_from_agent((struct sockaddr *)&ss) || atomic_load(&active) >= MAX_FORWARDS) {
		char s[64];
		addr_str((struct sockaddr *)&ss, s, sizeof s);
		logm("forward: refused %s", s);
		close(c);
		return;
	}
	struct job *j = calloc(1, sizeof *j);
	if (!j) {
		close(c);
		return;
	}
	struct sockaddr_in *v4 = (struct sockaddr_in *)&ss;
	struct in6_addr *v6 = &((struct sockaddr_in6 *)&ss)->sin6_addr;
	uint32_t from = 0;
	if (ss.ss_family == AF_INET)
		from = ntohl(v4->sin_addr.s_addr);
	else if (IN6_IS_ADDR_V4MAPPED(v6))
		from = (uint32_t)v6->s6_addr[12] << 24;
	*j = (struct job){ .fd = c, .port = target_port, .local = from >> 24 == 127 || (ss.ss_family == AF_INET6 && IN6_IS_ADDR_LOOPBACK(v6)) };
	snprintf(j->host, sizeof j->host, "%s", target);
	atomic_fetch_add(&active, 1);
	if (!start_thread(forward_thread, j)) {
		atomic_fetch_sub(&active, 1);
		free(j);
		close(c);
	}
}

int forward_open(const char *to)
{
	static int fd = -1, port;
	char host[sizeof target];
	int p;
	if (parse_hostport(to, host, sizeof host, &p, 443) < 0 || p <= 0)
		return -1;
	if (fd < 0) {
		fd = open_listen_tcp("", 0);
		struct sockaddr_storage ss;
		socklen_t len = sizeof ss;
		if (fd < 0 || getsockname(fd, (struct sockaddr *)&ss, &len) < 0) {
			logm("forward: cannot listen: %s", strerror(errno));
			return -1;
		}
		port = ntohs(ss.ss_family == AF_INET6 ? ((struct sockaddr_in6 *)&ss)->sin6_port : ((struct sockaddr_in *)&ss)->sin_port);
		set_nonblock(fd);
		loop_add(fd, POLLIN, on_forward, NULL);
	}
	snprintf(target, sizeof target, "%s", host);
	target_port = p;
	return port;
}
