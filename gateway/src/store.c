/* hedy-gateway: configuration, paired devices and the message store. */
#include "gw.h"

#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <ifaddrs.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

struct config cfg;
struct device devices[MAX_DEVICES];
uint8_t gateway_id[16];

static char *trim(char *s)
{
	while (isspace((unsigned char)*s))
		s++;
	char *e = s + strlen(s);
	while (e > s && isspace((unsigned char)e[-1]))
		*--e = 0;
	return s;
}

/* Problems found by config_load / config_validate, for `hedy-gateway check`. */
#define MAX_CFG_MSGS 32
static struct {
	bool warning;
	char text[200];
} cfg_msgs[MAX_CFG_MSGS];
static int ncfg_msgs;

static void PRINTF(2, 3) cfg_msg(bool warning, const char *fmt, ...)
{
	char text[200];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(text, sizeof text, fmt, ap);
	va_end(ap);
	logm("%s", text);
	if (ncfg_msgs < MAX_CFG_MSGS) {
		cfg_msgs[ncfg_msgs].warning = warning;
		snprintf(cfg_msgs[ncfg_msgs].text, sizeof cfg_msgs[0].text, "%s", text);
		ncfg_msgs++;
	}
}

#define SETSTR(field)                                                                     \
	do {                                                                              \
		if (strlen(v) >= sizeof cfg.field)                                        \
			cfg_msg(false, "line %d: %s is too long", line, k);           \
		snprintf(cfg.field, sizeof cfg.field, "%s", v);                           \
	} while (0)
#define SETINT(field, lo, hi)                                                             \
	do {                                                                              \
		char *end;                                                                \
		long n = strtol(v, &end, 10);                                             \
		if (!*v || *end || n < (lo) || n > (hi))                                  \
			cfg_msg(false, "line %d: %s must be a number from %d to %d", line, k, (lo), (hi)); \
		else                                                                      \
			cfg.field = (int)n;                                               \
	} while (0)

void config_defaults(void)
{
	memset(&cfg, 0, sizeof cfg);
	snprintf(cfg.name, sizeof cfg.name, "Hedy gateway");
	snprintf(cfg.state_dir, sizeof cfg.state_dir, "/etc/hedy");
	snprintf(cfg.sip_server, sizeof cfg.sip_server, "127.0.0.1:5060");
	snprintf(cfg.sip_user, sizeof cfg.sip_user, "hedy");
	cfg.sip_port = 5070;
	cfg.rtp_port = 7790;
	cfg.media_port = 7789;
	snprintf(cfg.status_file, sizeof cfg.status_file, "/tmp/hedy-gateway.json");
}

int config_load(const char *path)
{
	size_t len;
	char *data = read_file(path, &len);
	if (!data) {
		cfg_msg(false, "cannot read config %s: %s", path, strerror(errno));
		return -1;
	}
	int line = 0, rc = 0;
	for (char *save = NULL, *l = strtok_r(data, "\n", &save); l; l = strtok_r(NULL, "\n", &save)) {
		line++;
		char *s = trim(l);
		if (!*s || *s == '#' || *s == ';')
			continue;
		char *eq = strchr(s, '=');
		if (!eq) {
			cfg_msg(false, "line %d: expected key=value", line);
			rc = -1;
			continue;
		}
		*eq = 0;
		char *k = trim(s), *v = trim(eq + 1);
		if (!strcmp(k, "name")) SETSTR(name);
		else if (!strcmp(k, "state_dir")) SETSTR(state_dir);
		else if (!strcmp(k, "sip_server")) SETSTR(sip_server);
		else if (!strcmp(k, "sip_user")) SETSTR(sip_user);
		else if (!strcmp(k, "sip_password")) SETSTR(sip_password);
		else if (!strcmp(k, "sip_bind")) continue; /* Obsolete: follow the PBX route. */
		else if (!strcmp(k, "sip_port")) SETINT(sip_port, 1, 65535);
		else if (!strcmp(k, "rtp_port")) SETINT(rtp_port, 1, 65534);
		else if (!strcmp(k, "control_listen")) SETSTR(control_listen);
		else if (!strcmp(k, "media_port")) {
			if (parse_listener(v, cfg.media_host, sizeof cfg.media_host, &cfg.media_port, 0) < 0) {
				cfg_msg(false, "line %d: media_port expects a port or address:port", line);
				rc = -1;
			}
		}
		else if (!strcmp(k, "relay")) SETSTR(relay);
		else if (!strcmp(k, "push")) SETSTR(push);
		else if (!strcmp(k, "lines")) SETSTR(lines);
		else if (!strcmp(k, "line_state")) SETSTR(line_state);
		else if (!strcmp(k, "status_file")) SETSTR(status_file);
		else if (!strcmp(k, "verbose")) SETINT(verbose, 0, 3);
		else if (!strcmp(k, "direct")) {
			if (!*v)
				cfg.direct_explicit = true;
			else if (cfg.ndirect == MAX_DIRECT)
				cfg_msg(false, "line %d: more than %d direct addresses", line, MAX_DIRECT);
			else {
				if (strlen(v) >= sizeof cfg.direct[0])
					cfg_msg(false, "line %d: direct is too long", line);
				snprintf(cfg.direct[cfg.ndirect++], sizeof cfg.direct[0], "%s", v);
			}
		} else {
			cfg_msg(true, "line %d: unknown key %s (ignored)", line, k);
		}
	}
	free(data);
	return rc;
}

static bool hostport_ok(const char *s, bool need_port)
{
	char host[128];
	int port;
	if (parse_hostport(s, host, sizeof host, &port, need_port ? 0 : 1) < 0 || !host[0] || port <= 0 || port > 65535)
		return false;
	for (const char *c = host; *c; c++)
		if (isspace((unsigned char)*c) || strchr("\"<>@;/?#", *c))
			return false;
	return true;
}

static bool token_ok(const char *s)
{
	for (; *s; s++)
		if (isspace((unsigned char)*s) || strchr("\"<>@;:/?#", *s))
			return false;
	return true;
}

/* Semantic checks of the loaded configuration (after config_load). */
void config_validate(void)
{
	if (!cfg.name[0])
		cfg_msg(false, "name is empty");
	if (cfg.state_dir[0] != '/')
		cfg_msg(false, "state_dir must be an absolute path");
	if (!hostport_ok(cfg.sip_server, false))
		cfg_msg(false, "sip_server: expected host or host:port");
	if (!cfg.sip_user[0] || !token_ok(cfg.sip_user))
		cfg_msg(false, "sip_user: invalid account name");
	if (!cfg.sip_password[0])
		cfg_msg(true, "sip_password is not set");
	char listen_host[128];
	int listen_port;
	if (cfg.control_listen[0] && parse_listener(cfg.control_listen, listen_host, sizeof listen_host, &listen_port, 7788) < 0)
		cfg_msg(false, "control_listen: expected address:port");
	for (int i = 0; i < cfg.ndirect; i++)
		if (!hostport_ok(cfg.direct[i], true))
			cfg_msg(false, "direct %s: expected host:port", cfg.direct[i]);
	struct url u;
	if (cfg.relay[0] && url_parse(cfg.relay, &u) < 0)
		cfg_msg(false, "relay: expected an https:// URL");
	if (cfg.push[0] && strcmp(cfg.push, "off") && url_parse(cfg.push, &u) < 0)
		cfg_msg(false, "push: expected an https:// URL or off");
	if (cfg.line_state[0] && cfg.line_state[0] != '/')
		cfg_msg(false, "line_state must be an absolute path");
	if (cfg.status_file[0] && cfg.status_file[0] != '/')
		cfg_msg(false, "status_file must be an absolute path");
	if (cfg.sip_port == cfg.rtp_port || cfg.sip_port == cfg.rtp_port + 1)
		cfg_msg(false, "sip_port and rtp_port (RTP and RTCP) overlap");
}

static bool usable_direct_ip(const char *ip)
{
	struct in_addr v4;
	struct in6_addr v6;
	if (inet_pton(AF_INET, ip, &v4) == 1) {
		uint32_t address = ntohl(v4.s_addr);
		return address != INADDR_ANY && (address >> 24) != 127;
	}
	return inet_pton(AF_INET6, ip, &v6) == 1 &&
	       !IN6_IS_ADDR_LOOPBACK(&v6) && !IN6_IS_ADDR_UNSPECIFIED(&v6) &&
	       !IN6_IS_ADDR_LINKLOCAL(&v6);
}

static void lan_direct_ip(char ip[64])
{
	ip[0] = 0;
	struct ifaddrs *addresses;
	if (getifaddrs(&addresses) < 0)
		return;
	for (const struct ifaddrs *a = addresses; a; a = a->ifa_next) {
		if (!a->ifa_addr || a->ifa_addr->sa_family != AF_INET || strcmp(a->ifa_name, "br-lan"))
			continue;
		const struct sockaddr_in *lan = (const struct sockaddr_in *)a->ifa_addr;
		if (inet_ntop(AF_INET, &lan->sin_addr, ip, 64) && usable_direct_ip(ip))
			break;
		ip[0] = 0;
	}
	freeifaddrs(addresses);
}

/* Pairing needs an address reachable from the terminal. */
void auto_direct(char *out, size_t n)
{
	out[0] = 0;
	char host[128], ip[64] = "";
	int cport = 7788;
	char listen[128] = "";
	if (cfg.control_listen[0] &&
	    parse_listener(cfg.control_listen, listen, sizeof listen, &cport, 7788) < 0)
		return;
	if (listen[0] && strcmp(listen, "0.0.0.0") && strcmp(listen, "::")) {
		if (!usable_direct_ip(listen))
			return;
		snprintf(out, n, strchr(listen, ':') ? "[%s]:%d" : "%s:%d", listen, cport);
		return;
	}

	int port;
	struct sockaddr_storage ss;
	socklen_t len;
	if (parse_hostport(cfg.sip_server, host, sizeof host, &port, 5060) < 0 ||
	    resolve_addr(host, port, SOCK_DGRAM, &ss, &len) < 0 ||
	    local_ip_toward((struct sockaddr *)&ss, len, ip, sizeof ip) < 0 ||
	    !usable_direct_ip(ip))
		lan_direct_ip(ip);
	if (ip[0])
		snprintf(out, n, strchr(ip, ':') ? "[%s]:%d" : "%s:%d", ip, cport);
}

/* `hedy-gateway check`: load and validate a config file without using it. */
int config_check(const char *path, bool as_json)
{
	ncfg_msgs = 0;
	config_defaults();
	config_load(path);
	if (access(path, R_OK) == 0)
		config_validate();
	int errors = 0;
	for (int i = 0; i < ncfg_msgs; i++)
		errors += !cfg_msgs[i].warning;
	char ad[160];
	auto_direct(ad, sizeof ad);
	if (as_json) {
		json_object *o = json_object_new_object(), *e = json_object_new_array(), *w = json_object_new_array();
		for (int i = 0; i < ncfg_msgs; i++)
			json_object_array_add(cfg_msgs[i].warning ? w : e, json_object_new_string(cfg_msgs[i].text));
		json_object_object_add(o, "ok", json_object_new_boolean(errors == 0));
		json_object_object_add(o, "errors", e);
		json_object_object_add(o, "warnings", w);
		json_object_object_add(o, "auto_direct", json_object_new_string(ad));
		printf("%s\n", json_object_to_json_string_ext(o, JSON_C_TO_STRING_PLAIN | JSON_C_TO_STRING_NOSLASHESCAPE));
		json_object_put(o);
	} else {
		for (int i = 0; i < ncfg_msgs; i++)
			printf("%s: %s\n", cfg_msgs[i].warning ? "warning" : "error", cfg_msgs[i].text);
		printf("direct (automatic): %s\n", ad[0] ? ad : "-");
		printf("%s\n", errors ? "config has errors" : "config ok");
	}
	return errors ? 1 : 0;
}

static void path_join(char *out, size_t n, const char *a, const char *b)
{
	snprintf(out, n, "%s/%s", cfg.state_dir, a);
	if (b) {
		size_t l = strlen(out);
		snprintf(out + l, n - l, "/%s", b);
	}
}

int state_init(void)
{
	char p[512];
	mkdir(cfg.state_dir, 0700);
	path_join(p, sizeof p, "devices", NULL);
	mkdir(p, 0700);
	path_join(p, sizeof p, "gateway.id", NULL);
	char *s = read_file(p, NULL);
	if (s && b64url_decode(trim(s), gateway_id, 16) == 16) {
		free(s);
		return 0;
	}
	free(s);
	random_bytes(gateway_id, 16);
	char b[32];
	b64url_encode(gateway_id, 16, b);
	strcat(b, "\n");
	if (write_file_atomic(p, b, strlen(b), 0600) < 0) {
		logm("cannot write %s: %s", p, strerror(errno));
		return -1;
	}
	return 0;
}

/* ---- devices ---- */

static int device_id_decode(const char *text, uint8_t id[16])
{
	if (strlen(text) != 32 || strspn(text, "0123456789abcdef") != 32)
		return -1;
	return hex_decode(text, id, 16);
}

static void migrate_device_ids(const char *dir)
{
	DIR *entries = opendir(dir);
	if (!entries)
		return;
	struct dirent *entry;
	while ((entry = readdir(entries))) {
		uint8_t id[16];
		char canonical[32], hex[33], source[600], target[600];
		if (strlen(entry->d_name) != 22 || b64url_decode(entry->d_name, id, 16) != 16)
			continue;
		b64url_encode(id, 16, canonical);
		if (strcmp(entry->d_name, canonical))
			continue;
		hex_encode(id, 16, hex);
		snprintf(source, sizeof source, "%s/%s", dir, canonical);
		snprintf(target, sizeof target, "%s/%s", dir, hex);
		struct stat old, current;
		if (lstat(source, &old) < 0 || !S_ISREG(old.st_mode))
			continue;
		if (link(source, target) == 0 ||
		    (lstat(target, &current) == 0 && old.st_dev == current.st_dev && old.st_ino == current.st_ino))
			unlink(source);
	}
	closedir(entries);
}

static int device_parse(struct device *d, const char *name, char *data)
{
	memset(d, 0, sizeof *d);
	if (device_id_decode(name, d->id) != 16)
		return -1;
	snprintf(d->id_hex, sizeof d->id_hex, "%s", name);
	bool have_psk = false;
	for (char *save = NULL, *l = strtok_r(data, "\n", &save); l; l = strtok_r(NULL, "\n", &save)) {
		char *eq = strchr(l, '=');
		if (!eq)
			continue;
		*eq = 0;
		char *k = l, *v = eq + 1;
		if (!strcmp(k, "name")) snprintf(d->name, sizeof d->name, "%s", v);
		else if (!strcmp(k, "psk")) have_psk = b64url_decode(v, d->psk, 32) == 32;
		else if (!strcmp(k, "push_voip")) snprintf(d->push_voip, sizeof d->push_voip, "%s", v);
		else if (!strcmp(k, "push_alert")) snprintf(d->push_alert, sizeof d->push_alert, "%s", v);
		else if (!strcmp(k, "topic")) snprintf(d->topic, sizeof d->topic, "%s", v);
		else if (!strcmp(k, "sandbox")) d->sandbox = atoi(v) != 0;
		else if (!strcmp(k, "created")) d->created = atoll(v);
		else if (!strcmp(k, "acked")) d->acked = strtoull(v, NULL, 10);
	}
	if (!have_psk)
		return -1;
	d->used = true;
	return 0;
}

int devices_load(void)
{
	char p[512];
	memset(devices, 0, sizeof devices);
	path_join(p, sizeof p, "devices", NULL);
	migrate_device_ids(p);
	DIR *dir = opendir(p);
	if (!dir)
		return 0;
	int n = 0;
	struct dirent *e;
	while ((e = readdir(dir)) && n < MAX_DEVICES) {
		if (e->d_name[0] == '.' || strlen(e->d_name) != 32)
			continue;
		char f[600];
		snprintf(f, sizeof f, "%s/%s", p, e->d_name);
		char *data = read_file(f, NULL);
		if (!data)
			continue;
		if (device_parse(&devices[n], e->d_name, data) == 0)
			n++;
		else
			logm("ignoring malformed device record %s", e->d_name);
		free(data);
	}
	closedir(dir);
	return n;
}

struct device *device_find(const uint8_t id[16])
{
	for (int i = 0; i < MAX_DEVICES; i++)
		if (devices[i].used && ct_equal(devices[i].id, id, 16))
			return &devices[i];
	return NULL;
}

static void device_name_from(struct device *d, const char *data);

/* Find a device for a handshake, picking up records created or revoked by
 * `hedy-gateway pair` / `revoke` while the daemon runs. */
struct device *device_lookup(const uint8_t id[16])
{
	char b[33], p[512];
	hex_encode(id, 16, b);
	path_join(p, sizeof p, "devices", b);
	char *data = read_file(p, NULL);
	struct device *d = device_find(id);
	if (!data) {
		if (d) {
			logm("device %s was revoked", d->name);
			d->used = false;
		}
		return NULL;
	}
	if (d)
		device_name_from(d, data);
	if (!d) {
		for (int i = 0; i < MAX_DEVICES; i++)
			if (!devices[i].used) {
				if (device_parse(&devices[i], b, data) == 0)
					d = &devices[i];
				break;
			}
	}
	free(data);
	return d;
}

/* Its record was removed by `hedy-gateway revoke` while the daemon runs. */
bool device_revoked(const struct device *d)
{
	char p[512];
	struct stat st;
	path_join(p, sizeof p, "devices", NULL);
	if (stat(p, &st) < 0)
		return false;
	path_join(p, sizeof p, "devices", d->id_hex);
	return stat(p, &st) < 0 && errno == ENOENT;
}

struct device *device_find_hex(const char *id)
{
	uint8_t b[16];
	if (device_id_decode(id, b) != 16)
		return NULL;
	return device_find(b);
}

/* The name in a record file wins over the one in memory: `hedy-gateway
 * rename` changes the file while the daemon runs. */
static void device_name_from(struct device *d, const char *data)
{
	for (const char *l = data; l && *l; l = strchr(l, '\n') ? strchr(l, '\n') + 1 : NULL)
		if (!strncmp(l, "name=", 5)) {
			size_t n = strcspn(l + 5, "\n");
			if (n >= sizeof d->name)
				n = sizeof d->name - 1;
			memcpy(d->name, l + 5, n);
			d->name[n] = 0;
			return;
		}
}

#define PAIR_TTL_SECONDS (10 * 60)

static int pending_dir(char dir[64], bool create)
{
	char id[32];
	struct stat st;
	b64url_encode(gateway_id, 16, id);
	snprintf(dir, 64, "/tmp/hedy-pair-%s", id);
	if (create && mkdir(dir, 0700) < 0 && errno != EEXIST)
		return -1;
	if (lstat(dir, &st) < 0 || !S_ISDIR(st.st_mode) ||
	    st.st_uid != geteuid() || (st.st_mode & 077) != 0)
		return -1;
	return 0;
}

static void pending_prune(const char *dir)
{
	DIR *dp = opendir(dir);
	if (!dp)
		return;
	struct dirent *entry;
	time_t cutoff = time(NULL) - PAIR_TTL_SECONDS;
	while ((entry = readdir(dp))) {
		if (entry->d_name[0] == '.')
			continue;
		char path[320];
		struct stat st;
		snprintf(path, sizeof path, "%s/%s", dir, entry->d_name);
		if (lstat(path, &st) == 0 && st.st_mtime < cutoff)
			unlink(path);
	}
	closedir(dp);
}

int device_pending_load(const uint8_t id[16], struct device *d)
{
	char dir[64], path[100], name[33];
	if (pending_dir(dir, false) < 0)
		return -1;
	hex_encode(id, 16, name);
	snprintf(path, sizeof path, "%s/%s", dir, name);
	char *data = read_file(path, NULL);
	if (!data)
		return -1;
	int rc = device_parse(d, name, data);
	free(data);
	if (rc == 0 && d->created < time(NULL) - PAIR_TTL_SECONDS) {
		unlink(path);
		rc = -1;
	}
	return rc;
}

static int device_write(struct device *d, bool pending)
{
	char p[512], psk[48], buf[1200];
	if (pending) {
		char dir[64];
		if (pending_dir(dir, true) < 0)
			return -1;
		pending_prune(dir);
		snprintf(p, sizeof p, "%s/%s", dir, d->id_hex);
	} else {
		path_join(p, sizeof p, "devices", d->id_hex);
	}
	char *old = read_file(p, NULL);
	if (old) {
		device_name_from(d, old);
		free(old);
	}
	b64url_encode(d->psk, 32, psk);
	int n = snprintf(buf, sizeof buf,
	                 "name=%s\npsk=%s\ncreated=%lld\npush_voip=%s\npush_alert=%s\ntopic=%s\nsandbox=%d\nacked=%llu\n",
	                 d->name, psk, (long long)d->created, d->push_voip, d->push_alert, d->topic, d->sandbox ? 1 : 0,
	                 (unsigned long long)d->acked);
	int rc = write_file_atomic(p, buf, (size_t)n, 0600);
	memset(psk, 0, sizeof psk);
	memset(buf, 0, sizeof buf);
	return rc;
}

int device_save(struct device *d)
{
	return device_write(d, false);
}

struct device *device_confirm(struct device *pending)
{
	struct device *existing = device_lookup(pending->id);
	if (existing)
		return ct_equal(existing->psk, pending->psk, 32) ? existing : NULL;

	struct device record;
	if (device_pending_load(pending->id, &record) < 0 ||
	    !ct_equal(record.psk, pending->psk, 32))
		return NULL;

	for (int i = 0; i < MAX_DEVICES; i++) {
		if (devices[i].used)
			continue;
		record.created = time(NULL);
		if (device_save(&record) < 0)
			return NULL;
		devices[i] = record;
		char dir[64], path[100];
		if (pending_dir(dir, false) == 0) {
			snprintf(path, sizeof path, "%s/%s", dir, record.id_hex);
			unlink(path);
		}
		return &devices[i];
	}
	return NULL;
}

struct device *device_create(const char *name, bool pending)
{
	for (int i = 0; i < MAX_DEVICES; i++) {
		if (devices[i].used)
			continue;
		struct device *d = &devices[i];
		memset(d, 0, sizeof *d);
		random_bytes(d->id, 16);
		random_bytes(d->psk, 32);
		hex_encode(d->id, 16, d->id_hex);
		snprintf(d->name, sizeof d->name, "%s", name);
		for (char *c = d->name; *c; c++)
			if (*c == '\n' || *c == '\r')
				*c = ' ';
		d->created = (int64_t)time(NULL);
		d->used = true;
		if (device_write(d, pending) < 0) {
			d->used = false;
			return NULL;
		}
		return d;
	}
	return NULL;
}

/* Rewrites the name line of a record, keeping everything else. */
int device_rename(const char *id_hex, const char *name)
{
	struct device *d = device_find_hex(id_hex);
	if (!d)
		return -1;
	char p[512], *data;
	path_join(p, sizeof p, "devices", d->id_hex);
	if (!(data = read_file(p, NULL)))
		return -1;
	size_t cap = strlen(data) + sizeof d->name + 16, n = 0;
	char *out = malloc(cap);
	if (!out) {
		free(data);
		return -1;
	}
	char clean[sizeof d->name];
	snprintf(clean, sizeof clean, "%s", name);
	for (char *c = clean; *c; c++)
		if (*c == '\n' || *c == '\r')
			*c = ' ';
	n += (size_t)snprintf(out, cap, "name=%s\n", clean);
	for (char *save = NULL, *l = strtok_r(data, "\n", &save); l; l = strtok_r(NULL, "\n", &save))
		if (strncmp(l, "name=", 5))
			n += (size_t)snprintf(out + n, cap - n, "%s\n", l);
	int rc = write_file_atomic(p, out, n, 0600);
	memset(out, 0, n);
	memset(data, 0, strlen(data));
	free(out);
	free(data);
	if (rc == 0)
		snprintf(d->name, sizeof d->name, "%s", clean);
	return rc;
}

int device_revoke(const char *id_hex)
{
	struct device *d = device_find_hex(id_hex);
	if (!d)
		return -1;
	char p[512];
	path_join(p, sizeof p, "devices", d->id_hex);
	if (unlink(p) < 0)
		return -1;
	memset(d, 0, sizeof *d);
	return 0;
}

/* ---- messages ---- */

struct message {
	uint64_t seq;
	char from[64];
	char *body;
	int64_t time;
};
static struct message msgs[MAX_MESSAGES];
static int msg_head, msg_count; /* ring: oldest at msg_head */
static uint64_t msg_last;
static int file_lines;

static void msg_push(uint64_t seq, const char *from, const char *body, int64_t t)
{
	struct message *m;
	if (msg_count == MAX_MESSAGES) {
		m = &msgs[msg_head];
		free(m->body);
		msg_head = (msg_head + 1) % MAX_MESSAGES;
	} else {
		m = &msgs[(msg_head + msg_count) % MAX_MESSAGES];
		msg_count++;
	}
	m->seq = seq;
	snprintf(m->from, sizeof m->from, "%s", from);
	m->body = strdup(body);
	m->time = t;
	if (seq > msg_last)
		msg_last = seq;
}

static json_object *msg_obj(const struct message *m)
{
	json_object *o = json_object_new_object();
	json_object_object_add(o, "seq", json_object_new_int64((int64_t)m->seq));
	json_object_object_add(o, "from", json_object_new_string(m->from));
	json_object_object_add(o, "body", json_object_new_string(m->body ? m->body : ""));
	json_object_object_add(o, "time", json_object_new_int64(m->time));
	return o;
}

static int messages_rewrite(void)
{
	char p[512];
	path_join(p, sizeof p, "messages.jsonl", NULL);
	size_t cap = 4096, n = 0;
	char *buf = malloc(cap);
	if (!buf)
		return -1;
	for (int i = 0; i < msg_count; i++) {
		json_object *o = msg_obj(&msgs[(msg_head + i) % MAX_MESSAGES]);
		const char *s = json_object_to_json_string_ext(o, JSON_C_TO_STRING_PLAIN);
		size_t l = strlen(s);
		if (n + l + 2 > cap) {
			cap = (n + l + 2) * 2;
			char *nb = realloc(buf, cap);
			if (!nb) {
				free(buf);
				json_object_put(o);
				return -1;
			}
			buf = nb;
		}
		memcpy(buf + n, s, l);
		n += l;
		buf[n++] = '\n';
		json_object_put(o);
	}
	int rc = write_file_atomic(p, buf, n, 0600);
	free(buf);
	file_lines = msg_count;
	return rc;
}

int messages_load(void)
{
	char p[512];
	path_join(p, sizeof p, "messages.jsonl", NULL);
	char *data = read_file(p, NULL);
	file_lines = 0;
	if (!data)
		return 0;
	for (char *save = NULL, *l = strtok_r(data, "\n", &save); l; l = strtok_r(NULL, "\n", &save)) {
		json_object *o = json_tokener_parse(l), *v;
		file_lines++;
		if (!o)
			continue;
		uint64_t seq = json_object_object_get_ex(o, "seq", &v) ? (uint64_t)json_object_get_int64(v) : 0;
		const char *from = json_object_object_get_ex(o, "from", &v) ? json_object_get_string(v) : "";
		const char *body = json_object_object_get_ex(o, "body", &v) ? json_object_get_string(v) : "";
		int64_t t = json_object_object_get_ex(o, "time", &v) ? json_object_get_int64(v) : 0;
		if (seq > msg_last)
			msg_push(seq, from, body, t);
		json_object_put(o);
	}
	free(data);
	return msg_count;
}

uint64_t message_add(const char *from, const char *body, int64_t t)
{
	uint64_t seq = msg_last + 1;
	msg_push(seq, from, body, t);
	char p[512];
	path_join(p, sizeof p, "messages.jsonl", NULL);
	if (file_lines >= MAX_MESSAGES + 500) {
		if (messages_rewrite() < 0)
			logm("cannot rewrite message store: %s", strerror(errno));
		return seq;
	}
	json_object *o = message_json(seq);
	FILE *f = fopen(p, "a");
	if (f) {
		fchmod(fileno(f), 0600);
		fprintf(f, "%s\n", json_object_to_json_string_ext(o, JSON_C_TO_STRING_PLAIN));
		fflush(f);
		fsync(fileno(f));
		fclose(f);
		file_lines++;
	} else {
		logm("cannot append to message store: %s", strerror(errno));
	}
	json_object_put(o);
	return seq;
}

json_object *message_json(uint64_t seq)
{
	for (int i = msg_count - 1; i >= 0; i--) {
		const struct message *m = &msgs[(msg_head + i) % MAX_MESSAGES];
		if (m->seq == seq)
			return msg_obj(m);
		if (m->seq < seq)
			break;
	}
	return NULL;
}

json_object *messages_after(uint64_t after, int limit, uint64_t *last, bool *more)
{
	json_object *a = json_object_new_array();
	*last = after;
	*more = false;
	int n = 0;
	for (int i = 0; i < msg_count; i++) {
		const struct message *m = &msgs[(msg_head + i) % MAX_MESSAGES];
		if (m->seq <= after)
			continue;
		if (n == limit) {
			*more = true;
			break;
		}
		json_object_array_add(a, msg_obj(m));
		*last = m->seq;
		n++;
	}
	if (!n)
		*last = msg_last > after ? after : msg_last;
	return a;
}

uint64_t messages_last_seq(void)
{
	return msg_last;
}

void line_state_read(bool *registered, char *number, size_t nn, char *access, size_t an)
{
	*registered = sip_registered();
	number[0] = access[0] = 0;
	if (!cfg.line_state[0])
		return;
	char *data = read_file(cfg.line_state, NULL);
	if (!data) {
		*registered = false;
		return;
	}
	for (char *save = NULL, *l = strtok_r(data, "\n", &save); l; l = strtok_r(NULL, "\n", &save)) {
		char *eq = strchr(l, '=');
		if (!eq)
			continue;
		*eq = 0;
		if (!strcmp(l, "registered"))
			*registered = *registered && atoi(eq + 1) == 1;
		else if (!strcmp(l, "number"))
			snprintf(number, nn, "%s", eq + 1);
		else if (!strcmp(l, "access"))
			snprintf(access, an, "%s", eq + 1);
	}
	free(data);
}

char *pair_uri(const struct device *d)
{
	char gw[32], wire_id[32], psk[48], name[200], *out = malloc(2048);
	if (!out)
		return NULL;
	b64url_encode(gateway_id, 16, gw);
	b64url_encode(d->psk, 32, psk);
	url_encode(cfg.name, name, sizeof name);
	/* The pairing URI keeps the v1 encoding expected by installed clients. */
	b64url_encode(d->id, 16, wire_id);
	int n = snprintf(out, 2048, "hedy://pair?v=1&gw=%s&name=%s&device=%s&psk=%s", gw, name, wire_id, psk);
	for (int i = 0; i < cfg.ndirect; i++) {
		char e[300];
		url_encode(cfg.direct[i], e, sizeof e);
		n += snprintf(out + n, 2048 - (size_t)n, "&direct=%s", e);
	}
	if (cfg.relay[0]) {
		char e[600];
		url_encode(cfg.relay, e, sizeof e);
		snprintf(out + n, 2048 - (size_t)n, "&relay=%s", e);
	}
	memset(psk, 0, sizeof psk);
	return out;
}
