/* hedy-gateway: blocking TLS client helpers (used from helper threads). */
#include "gw.h"

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <unistd.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>

static SSL_CTX *ctx;
static pthread_once_t ctx_once = PTHREAD_ONCE_INIT;

static void ctx_init(void)
{
	ctx = SSL_CTX_new(TLS_client_method());
	if (!ctx)
		return;
	SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
	SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
	SSL_CTX_set_default_verify_paths(ctx);
	/* OpenWrt's ca-bundle */
	if (access("/etc/ssl/certs/ca-certificates.crt", R_OK) == 0)
		SSL_CTX_load_verify_locations(ctx, "/etc/ssl/certs/ca-certificates.crt", NULL);
	SSL_CTX_set_mode(ctx, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
}

int url_parse(const char *s, struct url *u)
{
	memset(u, 0, sizeof *u);
	if (strncmp(s, "https://", 8))
		return -1;
	s += 8;
	size_t hl = strcspn(s, "/");
	char hp[160];
	if (hl >= sizeof hp)
		return -1;
	memcpy(hp, s, hl);
	hp[hl] = 0;
	if (parse_hostport(hp, u->host, sizeof u->host, &u->port, 443) < 0)
		return -1;
	snprintf(u->path, sizeof u->path, "%s", s + hl);
	size_t pl = strlen(u->path);
	while (pl && u->path[pl - 1] == '/')
		u->path[--pl] = 0;
	return 0;
}

static int tcp_connect(const char *host, int port, int timeout_ms)
{
	struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM }, *res, *ai;
	char ps[8];
	snprintf(ps, sizeof ps, "%d", port);
	if (getaddrinfo(host, ps, &hints, &res) != 0)
		return -1;
	int fd = -1;
	for (ai = res; ai; ai = ai->ai_next) {
		fd = socket(ai->ai_family, ai->ai_socktype, 0);
		if (fd < 0)
			continue;
		fcntl(fd, F_SETFD, FD_CLOEXEC);
		int fl = fcntl(fd, F_GETFL);
		fcntl(fd, F_SETFL, fl | O_NONBLOCK);
		int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
		if (rc < 0 && errno == EINPROGRESS) {
			struct pollfd p = { .fd = fd, .events = POLLOUT };
			int err = 0;
			socklen_t el = sizeof err;
			if (poll(&p, 1, timeout_ms) == 1 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) == 0 && !err)
				rc = 0;
		}
		if (rc == 0) {
			fcntl(fd, F_SETFL, fl);
			struct timeval tv = { .tv_sec = 30 };
			setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
			setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
			int one = 1;
			setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one);
			break;
		}
		close(fd);
		fd = -1;
	}
	freeaddrinfo(res);
	return fd;
}

SSL *tls_open(const char *host, int port, int timeout_ms, int *fdp)
{
	pthread_once(&ctx_once, ctx_init);
	if (!ctx)
		return NULL;
	int fd = tcp_connect(host, port, timeout_ms);
	if (fd < 0)
		return NULL;
	SSL *ssl = SSL_new(ctx);
	if (!ssl) {
		close(fd);
		return NULL;
	}
	SSL_set_tlsext_host_name(ssl, host);
	SSL_set1_host(ssl, host);
	SSL_set_fd(ssl, fd);
	if (SSL_connect(ssl) != 1) {
		unsigned long e = ERR_get_error();
		char buf[200];
		ERR_error_string_n(e, buf, sizeof buf);
		logm("TLS to %s failed: %s (verify %ld)", host, buf, SSL_get_verify_result(ssl));
		ERR_clear_error();
		SSL_free(ssl);
		close(fd);
		return NULL;
	}
	*fdp = fd;
	return ssl;
}

void tls_close(SSL *ssl, int fd)
{
	if (ssl) {
		SSL_shutdown(ssl);
		SSL_free(ssl);
	}
	if (fd >= 0)
		close(fd);
	ERR_clear_error();
}

int tls_write_all(SSL *ssl, const void *buf, size_t n)
{
	const uint8_t *p = buf;
	while (n) {
		int w = SSL_write(ssl, p, (int)n);
		if (w <= 0)
			return -1;
		p += w;
		n -= (size_t)w;
	}
	return 0;
}

char *relay_token(void)
{
	static char token[64];
	if (token[0])
		return token;
	char p[512];
	snprintf(p, sizeof p, "%s/relay.token", cfg.state_dir);
	char *s = read_file(p, NULL);
	if (s) {
		size_t l = strcspn(s, "\r\n");
		if (l == 43) {
			memcpy(token, s, l);
			token[l] = 0;
		}
		free(s);
	}
	if (!token[0]) {
		uint8_t b[32];
		random_bytes(b, 32);
		b64url_encode(b, 32, token);
		char line[80];
		snprintf(line, sizeof line, "%s\n", token);
		if (write_file_atomic(p, line, strlen(line), 0600) < 0)
			logm("cannot write %s", p);
	}
	return token;
}
