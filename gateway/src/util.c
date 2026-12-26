/* hedy-gateway: small utilities. */
#include "gw.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <stdarg.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <openssl/rand.h>

static void vlog(const char *fmt, va_list ap)
{
	struct timespec ts;
	clock_gettime(CLOCK_REALTIME, &ts);
	struct tm tm;
	localtime_r(&ts.tv_sec, &tm);
	fprintf(stderr, "%02d:%02d:%02d.%03ld ", tm.tm_hour, tm.tm_min, tm.tm_sec, ts.tv_nsec / 1000000);
	vfprintf(stderr, fmt, ap);
	fputc('\n', stderr);
}

void logm(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	vlog(fmt, ap);
	va_end(ap);
}

void dbg(const char *fmt, ...)
{
	if (!cfg.verbose)
		return;
	va_list ap;
	va_start(ap, fmt);
	vlog(fmt, ap);
	va_end(ap);
}

int64_t now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

void random_bytes(void *buf, size_t n)
{
	if (RAND_bytes(buf, (int)n) != 1) {
		logm("fatal: RAND_bytes failed");
		abort();
	}
}

uint32_t random_u32(void)
{
	uint32_t v;
	random_bytes(&v, sizeof v);
	return v;
}

static const char B64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

size_t b64url_encode(const uint8_t *in, size_t n, char *out)
{
	size_t o = 0, i = 0;
	for (; i + 2 < n; i += 3) {
		uint32_t v = (uint32_t)in[i] << 16 | (uint32_t)in[i + 1] << 8 | in[i + 2];
		out[o++] = B64[v >> 18];
		out[o++] = B64[(v >> 12) & 63];
		out[o++] = B64[(v >> 6) & 63];
		out[o++] = B64[v & 63];
	}
	if (n - i == 1) {
		uint32_t v = (uint32_t)in[i] << 16;
		out[o++] = B64[v >> 18];
		out[o++] = B64[(v >> 12) & 63];
	} else if (n - i == 2) {
		uint32_t v = (uint32_t)in[i] << 16 | (uint32_t)in[i + 1] << 8;
		out[o++] = B64[v >> 18];
		out[o++] = B64[(v >> 12) & 63];
		out[o++] = B64[(v >> 6) & 63];
	}
	out[o] = 0;
	return o;
}

static int b64val(char c)
{
	if (c >= 'A' && c <= 'Z') return c - 'A';
	if (c >= 'a' && c <= 'z') return c - 'a' + 26;
	if (c >= '0' && c <= '9') return c - '0' + 52;
	if (c == '-' || c == '+') return 62;
	if (c == '_' || c == '/') return 63;
	return -1;
}

int b64url_decode(const char *in, uint8_t *out, size_t max)
{
	uint32_t acc = 0;
	int bits = 0;
	size_t o = 0;
	for (; *in && *in != '='; in++) {
		int v = b64val(*in);
		if (v < 0)
			return -1;
		acc = acc << 6 | (uint32_t)v;
		bits += 6;
		if (bits >= 8) {
			bits -= 8;
			if (o >= max)
				return -1;
			out[o++] = (uint8_t)(acc >> bits);
		}
	}
	return (int)o;
}

void hex_encode(const uint8_t *in, size_t n, char *out)
{
	static const char h[] = "0123456789abcdef";
	for (size_t i = 0; i < n; i++) {
		out[2 * i] = h[in[i] >> 4];
		out[2 * i + 1] = h[in[i] & 15];
	}
	out[2 * n] = 0;
}

int hex_decode(const char *in, uint8_t *out, size_t max)
{
	size_t n = strlen(in);
	if (n % 2 || n / 2 > max)
		return -1;
	for (size_t i = 0; i < n / 2; i++) {
		unsigned v;
		if (sscanf(in + 2 * i, "%2x", &v) != 1)
			return -1;
		out[i] = (uint8_t)v;
	}
	return (int)(n / 2);
}

int write_file_atomic(const char *path, const void *data, size_t len, int mode)
{
	char tmp[512];
	snprintf(tmp, sizeof tmp, "%s.tmpXXXXXX", path);
	int fd = mkstemp(tmp);
	if (fd < 0)
		return -1;
	fchmod(fd, (mode_t)mode);
	const uint8_t *p = data;
	while (len) {
		ssize_t w = write(fd, p, len);
		if (w < 0) {
			if (errno == EINTR)
				continue;
			close(fd);
			unlink(tmp);
			return -1;
		}
		p += w;
		len -= (size_t)w;
	}
	if (fsync(fd) < 0 || close(fd) < 0) {
		unlink(tmp);
		return -1;
	}
	if (rename(tmp, path) < 0) {
		unlink(tmp);
		return -1;
	}
	return 0;
}

char *read_file(const char *path, size_t *len)
{
	FILE *f = fopen(path, "rb");
	if (!f)
		return NULL;
	size_t cap = 4096, n = 0;
	char *buf = malloc(cap + 1);
	while (buf) {
		size_t r = fread(buf + n, 1, cap - n, f);
		n += r;
		if (n < cap)
			break;
		cap *= 2;
		char *nb = realloc(buf, cap + 1);
		if (!nb) {
			free(buf);
			buf = NULL;
		}
		buf = nb;
	}
	fclose(f);
	if (!buf)
		return NULL;
	buf[n] = 0;
	if (len)
		*len = n;
	return buf;
}

/* "host", "host:port", "[v6]:port", "v6" */
int parse_hostport(const char *s, char *host, size_t hl, int *port, int defport)
{
	*port = defport;
	if (s[0] == '[') {
		const char *e = strchr(s, ']');
		if (!e || (size_t)(e - s - 1) >= hl)
			return -1;
		memcpy(host, s + 1, (size_t)(e - s - 1));
		host[e - s - 1] = 0;
		if (e[1] == ':')
			*port = atoi(e + 2);
		return 0;
	}
	const char *c = strchr(s, ':');
	if (c && strchr(c + 1, ':'))
		c = NULL; /* bare IPv6 */
	size_t n = c ? (size_t)(c - s) : strlen(s);
	if (n >= hl)
		return -1;
	memcpy(host, s, n);
	host[n] = 0;
	if (c)
		*port = atoi(c + 1);
	return *port > 0 && *port < 65536 ? 0 : -1;
}

int resolve_addr(const char *host, int port, int socktype, struct sockaddr_storage *ss, socklen_t *len)
{
	struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = socktype }, *res;
	char ps[8];
	snprintf(ps, sizeof ps, "%d", port);
	if (getaddrinfo(host, ps, &hints, &res) != 0)
		return -1;
	memcpy(ss, res->ai_addr, res->ai_addrlen);
	*len = res->ai_addrlen;
	freeaddrinfo(res);
	return 0;
}

void addr_str(const struct sockaddr *sa, char *buf, size_t n)
{
	char h[INET6_ADDRSTRLEN] = "?";
	int port = 0;
	if (sa->sa_family == AF_INET) {
		const struct sockaddr_in *a = (const void *)sa;
		inet_ntop(AF_INET, &a->sin_addr, h, sizeof h);
		port = ntohs(a->sin_port);
		snprintf(buf, n, "%s:%d", h, port);
	} else if (sa->sa_family == AF_INET6) {
		const struct sockaddr_in6 *a = (const void *)sa;
		if (IN6_IS_ADDR_V4MAPPED(&a->sin6_addr)) {
			inet_ntop(AF_INET, &a->sin6_addr.s6_addr[12], h, sizeof h);
			snprintf(buf, n, "%s:%d", h, ntohs(a->sin6_port));
		} else {
			inet_ntop(AF_INET6, &a->sin6_addr, h, sizeof h);
			snprintf(buf, n, "[%s]:%d", h, ntohs(a->sin6_port));
		}
	} else {
		snprintf(buf, n, "?");
	}
}

/* Compare hosts, treating IPv4-mapped IPv6 as IPv4. */
static int host_bytes(const struct sockaddr *a, uint8_t out[16])
{
	if (a->sa_family == AF_INET) {
		memcpy(out, &((const struct sockaddr_in *)(const void *)a)->sin_addr, 4);
		return 4;
	}
	if (a->sa_family == AF_INET6) {
		const struct sockaddr_in6 *s = (const void *)a;
		if (IN6_IS_ADDR_V4MAPPED(&s->sin6_addr)) {
			memcpy(out, &s->sin6_addr.s6_addr[12], 4);
			return 4;
		}
		memcpy(out, &s->sin6_addr, 16);
		return 16;
	}
	return 0;
}

static int port_of(const struct sockaddr *a)
{
	if (a->sa_family == AF_INET)
		return ntohs(((const struct sockaddr_in *)(const void *)a)->sin_port);
	if (a->sa_family == AF_INET6)
		return ntohs(((const struct sockaddr_in6 *)(const void *)a)->sin6_port);
	return -1;
}

bool addr_same_host(const struct sockaddr *a, const struct sockaddr *b)
{
	uint8_t x[16], y[16];
	int n = host_bytes(a, x), m = host_bytes(b, y);
	return n && n == m && !memcmp(x, y, (size_t)n);
}

bool addr_equal(const struct sockaddr *a, const struct sockaddr *b)
{
	return addr_same_host(a, b) && port_of(a) == port_of(b);
}

void uuid_v4(char out[37])
{
	uint8_t b[16];
	random_bytes(b, 16);
	b[6] = (b[6] & 0x0f) | 0x40;
	b[8] = (b[8] & 0x3f) | 0x80;
	snprintf(out, 37, "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
	         b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]);
}

void url_encode(const char *in, char *out, size_t n)
{
	static const char h[] = "0123456789ABCDEF";
	size_t o = 0;
	for (; *in && o + 4 < n; in++) {
		unsigned char c = (unsigned char)*in;
		if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || strchr("-._~", c)) {
			out[o++] = (char)c;
		} else {
			out[o++] = '%';
			out[o++] = h[c >> 4];
			out[o++] = h[c & 15];
		}
	}
	out[o] = 0;
}

int set_nonblock(int fd)
{
	int fl = fcntl(fd, F_GETFL);
	if (fl < 0)
		return -1;
	fcntl(fd, F_SETFD, FD_CLOEXEC);
	return fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

/* Bind a socket; IPv6 wildcard is dual-stack. */
static int open_bound(const char *host, int port, int type)
{
	struct sockaddr_storage ss;
	socklen_t len;
	if (resolve_addr(host[0] ? host : "::", port, type, &ss, &len) < 0) {
		if (host[0] || resolve_addr("0.0.0.0", port, type, &ss, &len) < 0)
			return -1;
	}
	int fd = socket(ss.ss_family, type, 0);
	if (fd < 0 && ss.ss_family == AF_INET6 && !host[0]) {
		resolve_addr("0.0.0.0", port, type, &ss, &len);
		fd = socket(AF_INET, type, 0);
	}
	if (fd < 0)
		return -1;
	int one = 1, zero = 0;
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	if (ss.ss_family == AF_INET6)
		setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero);
	if (bind(fd, (struct sockaddr *)&ss, len) < 0) {
		close(fd);
		return -1;
	}
	set_nonblock(fd);
	return fd;
}

int parse_listener(const char *s, char *host, size_t size, int *port, int defport)
{
	if (*s && s[strspn(s, "0123456789")] == '\0') {
		long value = strtol(s, NULL, 10);
		if (value < 1 || value > 65535)
			return -1;
		host[0] = '\0';
		*port = (int)value;
		return 0;
	}

	const char *separator = strrchr(s, ':');
	const char *bracket = s[0] == '[' ? strchr(s, ']') : NULL;
	if (bracket && bracket[1] && bracket[1] != ':')
		return -1;
	if ((bracket && bracket[1] == ':') || (!bracket && separator == strchr(s, ':') && separator)) {
		const char *digits = separator + 1;
		if (!*digits || digits[strspn(digits, "0123456789")] || strtol(digits, NULL, 10) > 65535)
			return -1;
	}
	if (parse_hostport(s, host, size, port, defport) < 0 || *port < 1 || *port > 65535)
		return -1;
	return 0;
}

int open_listen_tcp(const char *spec, int defport)
{
	char host[128] = "";
	int port = defport;
	if (spec[0] && parse_listener(spec, host, sizeof host, &port, defport) < 0)
		return -1;
	if (!strcmp(host, "*") || !strcmp(host, "::"))
		host[0] = 0;
	int fd = open_bound(host, port, SOCK_STREAM);
	if (fd >= 0 && listen(fd, 16) < 0) {
		close(fd);
		return -1;
	}
	return fd;
}

int open_udp(const char *host, int port)
{
	char h[128];
	snprintf(h, sizeof h, "%s", host && strcmp(host, "::") && strcmp(host, "*") ? host : "");
	return open_bound(h, port, SOCK_DGRAM);
}

/* DSCP EF: routers and Wi-Fi put it in the queue for voice. Where that cannot be set, the packets go as before. An
 * IPv6 socket needs both, as it may carry IPv4 as well. */
void mark_voice(int fd)
{
	int tos = 0xb8;
	(void)setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, sizeof tos);
	(void)setsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &tos, sizeof tos);
}

int local_ip_toward(const struct sockaddr *dst, socklen_t dlen, char *out, size_t n)
{
	int fd = socket(dst->sa_family, SOCK_DGRAM, 0);
	if (fd < 0)
		return -1;
	struct sockaddr_storage ss;
	socklen_t len = sizeof ss;
	int rc = -1;
	if (connect(fd, dst, dlen) == 0 && getsockname(fd, (struct sockaddr *)&ss, &len) == 0) {
		if (ss.ss_family == AF_INET)
			rc = inet_ntop(AF_INET, &((struct sockaddr_in *)&ss)->sin_addr, out, (socklen_t)n) ? 0 : -1;
		else
			rc = inet_ntop(AF_INET6, &((struct sockaddr_in6 *)&ss)->sin6_addr, out, (socklen_t)n) ? 0 : -1;
	}
	close(fd);
	return rc;
}

bool start_thread(void *(*run)(void *), void *arg)
{
	pthread_t t;
	pthread_attr_t a;
	pthread_attr_init(&a);
	pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
	pthread_attr_setstacksize(&a, 128 * 1024);
	bool ok = pthread_create(&t, &a, run, arg) == 0;
	pthread_attr_destroy(&a);
	return ok;
}
