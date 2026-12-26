/* hedy-gateway: shared declarations. */
#ifndef HEDY_GW_H
#define HEDY_GW_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <netinet/in.h>
#include <time.h>
#include <json-c/json.h>

#define HEDY_VERSION "0.1.0"

#define MAX_DIRECT 8
#define MAX_SESSIONS 16
#define MAX_DEVICES 32
#define MAX_MESSAGES 2000
#define MAX_LINES 4

#define MEDIA_RATE 16000   /* app side timestamp rate */
#define FRAME_MS 20
#define L16_PT 118         /* payload type of L16/16000 in our offers; Asterisk has the same */

#if defined(__GNUC__)
#define PRINTF(a, b) __attribute__((format(printf, a, b)))
#else
#define PRINTF(a, b)
#endif

/* ---- configuration ---- */
struct config {
	char name[64];
	char state_dir[256];
	char sip_server[128];   /* host[:port] of the PBX */
	char sip_user[64];
	char sip_password[128];
	int sip_port;           /* local SIP port; 0 = 5070 */
	int rtp_port;           /* local RTP port toward the PBX */
	char control_listen[80];
	int media_port;
	char media_host[128];
	char direct[MAX_DIRECT + 1][128]; /* + the automatic address */
	int ndirect;
	bool direct_explicit;
	char relay[256];
	char push[256]; /* push service; defaults to the relay */
	char lines[160];        /* only these interfaces (or own IPv4 addresses) are lines; "": all with a default route */
	char line_state[256];
	char status_file[256];  /* runtime status for UIs (JSON); "" disables */   /* optional key=value file: registered, number, access */
	int verbose;
};
extern struct config cfg;

/* ---- util.c ---- */
void logm(const char *fmt, ...) PRINTF(1, 2);
void dbg(const char *fmt, ...) PRINTF(1, 2);
int64_t now_ms(void);
void random_bytes(void *buf, size_t n);
uint32_t random_u32(void);
size_t b64url_encode(const uint8_t *in, size_t n, char *out);
int b64url_decode(const char *in, uint8_t *out, size_t max);
void hex_encode(const uint8_t *in, size_t n, char *out);
int hex_decode(const char *in, uint8_t *out, size_t max);
int write_file_atomic(const char *path, const void *data, size_t len, int mode);
char *read_file(const char *path, size_t *len);
int parse_listener(const char *s, char *host, size_t size, int *port, int defport);
int parse_hostport(const char *s, char *host, size_t hl, int *port, int defport);
int resolve_addr(const char *host, int port, int socktype, struct sockaddr_storage *ss, socklen_t *len);
void addr_str(const struct sockaddr *sa, char *buf, size_t n);
bool addr_same_host(const struct sockaddr *a, const struct sockaddr *b);
bool addr_equal(const struct sockaddr *a, const struct sockaddr *b);
void uuid_v4(char out[37]);
void url_encode(const char *in, char *out, size_t n);
int set_nonblock(int fd);
bool start_thread(void *(*run)(void *), void *arg); /* detached, small stack */
int open_listen_tcp(const char *spec, int defport);
int open_udp(const char *host, int port);
void mark_voice(int fd); /* its packets go first */
int local_ip_toward(const struct sockaddr *dst, socklen_t dlen, char *out, size_t n);

/* ---- crypto.c ---- */
int x25519_keygen(uint8_t priv[32], uint8_t pub[32]);
int x25519_public(const uint8_t priv[32], uint8_t pub[32]);
int x25519_shared(const uint8_t priv[32], const uint8_t peer[32], uint8_t out[32]);
void sha256(const void *d, size_t n, uint8_t out[32]);
void hmac_sha256(const uint8_t *key, size_t kl, const void *d, size_t n, uint8_t out[32]);
void hkdf_extract(const uint8_t *salt, size_t sl, const uint8_t *ikm, size_t il, uint8_t prk[32]);
void hkdf_expand(const uint8_t prk[32], const uint8_t *info, size_t il, uint8_t *out, size_t len);
int aead_seal(const uint8_t key[32], const uint8_t nonce[12], const uint8_t *aad, size_t al,
              const uint8_t *pt, size_t pl, uint8_t *out);
int aead_open(const uint8_t key[32], const uint8_t nonce[12], const uint8_t *aad, size_t al,
              const uint8_t *ct, size_t cl, uint8_t *out);
void md5_hex(const char *s, char out[33]);
bool ct_equal(const void *a, const void *b, size_t n);

#define HELLO_LEN 69
struct hs_keys {
	uint8_t th[32];
	uint8_t c2s[32];
	uint8_t s2c[32];
	uint8_t confirm_key[32];
	uint8_t confirm[16];
};
/* Derive control keys (protocol §2.1). */
void hs_derive(const uint8_t psk[32], const uint8_t client_hello[HELLO_LEN], const uint8_t eph_s[32],
               const uint8_t rand_s[16], const uint8_t shared[32], struct hs_keys *k);
void control_nonce(uint64_t counter, uint8_t nonce[12]);
void media_nonce(uint32_t direction, uint32_t seq, uint8_t nonce[12]);

/* ---- store.c ---- */
struct device {
	bool used;
	uint8_t id[16];
	char id_hex[33];
	char name[64];
	uint8_t psk[32];
	char push_voip[200];
	char push_alert[200];
	char topic[128];
	bool sandbox;
	int64_t created;
	uint64_t acked;
};
extern struct device devices[MAX_DEVICES];
extern uint8_t gateway_id[16];

int config_load(const char *path);
void config_defaults(void);
void config_validate(void);
int config_check(const char *path, bool as_json); /* `check`: 0 if usable */
void auto_direct(char *out, size_t n);          /* reachable control address */
int state_init(void);
int devices_load(void);
struct device *device_find(const uint8_t id[16]);
struct device *device_find_hex(const char *id);
struct device *device_lookup(const uint8_t id[16]);
int device_save(struct device *d); /* keeps the name stored in the file */
int device_rename(const char *id_hex, const char *name);
struct device *device_create(const char *name, bool pending);
int device_pending_load(const uint8_t id[16], struct device *d);
struct device *device_confirm(struct device *pending);
int device_revoke(const char *id_hex);
bool device_revoked(const struct device *d);
int messages_load(void);
uint64_t message_add(const char *from, const char *body, int64_t t);
json_object *message_json(uint64_t seq);  /* NULL if gone */
json_object *messages_after(uint64_t after, int limit, uint64_t *last, bool *more);
uint64_t messages_last_seq(void);
void line_state_read(bool *registered, char *number, size_t nn, char *access, size_t an);
char *pair_uri(const struct device *d);

/* ---- loop (main.c) ---- */
typedef void (*fd_cb)(int fd, short revents, void *arg);
void loop_add(int fd, short events, fd_cb cb, void *arg);
void loop_mod(int fd, short events);
void loop_del(int fd);

/* ---- calls (sip.c) ---- */
enum call_state { CALL_IDLE, CALL_IN_RINGING, CALL_OUT_DIALING, CALL_OUT_EARLY, CALL_CONNECTED };
struct call {
	enum call_state state;
	char id[40];
	bool outgoing;
	char peer[64];        /* number */
	char name[64];
	int progress;         /* 0 none, 1 trying, 2 ringing, 3 early */
	const struct device *answered_by;
	int64_t started;
};
extern struct call call;

int sip_init(void);
void sip_tick(int64_t now);
int64_t sip_next_deadline(void);
const char *sip_dial(const char *id, const char *to);  /* NULL on success, else reason */
int sip_answer(const char *id, const struct device *by);
int sip_hangup(const char *id);
void sip_call_ack(const char *id);
int sip_message_send(const char *id, const char *to, const char *body);
bool sip_registered(void);
const char *sip_local_ip(void);

/* ---- control.c ---- */
int control_init(void);
void control_tick(int64_t now);
void control_send_device(const struct device *d, json_object *msg, bool calls); /* all sessions of one device */
void control_broadcast(json_object *msg, bool calls); /* consumes msg; calls: only sessions that want calls */
void control_broadcast_except(json_object *msg, const struct device *skip);
bool control_device_online(const struct device *d);
void control_state_changed(void);
json_object *media_json(void);
json_object *control_incoming_msg(void); /* call.incoming for the current call */

/* ---- media.c ---- */
int media_init(void);
int media_call_start(void);                 /* new key/session, codecs */
void media_call_stop(void);
void media_set_pbx(const char *ip, int port, int te_pt, int l16_pt); /* l16_pt < 0: PCMU */
void media_pbx_enable(bool on);             /* send audio toward the PBX */
void media_dtmf(const char *digits);
void media_tick(int64_t now);
int64_t media_next_deadline(void);
uint32_t media_session(void);
const uint8_t *media_key(void);
int media_rtp_port(void);
int64_t media_last_app(void);           /* 0 when no call */
void media_from_turn(const uint8_t *pkt, size_t n);

/* ---- lines.c: the ways out to the internet; a line is a number below MAX_LINES ---- */
void lines_init(void);
void lines_tick(int64_t now);
int64_t lines_next_deadline(void);
void lines_target(const struct sockaddr_in *a); /* the STUN server that they are tested with */
int lines_pick(int out[MAX_LINES]);             /* all there are, the best first; how many */
bool line_ok(int line);
bool line_beaten(int line);
void line_failed(int line);
int line_bind(int line, int fd);
void line_name(int line, char *out, size_t n);
json_object *lines_json(void);
int line_resolve4(const char *host, struct in_addr *out);
int line_connect(const char *host, int port, int timeout_ms, bool public_only, unsigned *tried, int *line);

/* ---- forward.c ---- */
int forward_open(const char *target); /* for the assistant; the port to connect to, or -1 */

/* ---- turn.c ---- */
int turn_init(void);
bool turn_credentials(char *host, size_t hl, int *port, char *user, size_t ul, char *pass, size_t pl);
void turn_call_start(void);
void turn_call_stop(void);
void turn_set_peer(const char *addr);
json_object *turn_candidate_msg(int which); /* 0: relay.candidate, 1: relay.standby; NULL until allocated */
bool turn_congested(void);
void turn_send(const uint8_t *data, size_t len);
void turn_tick(int64_t now);
int64_t turn_next_deadline(void);
/* test helpers */
int media_selftest(void);

/* ---- control sessions over the relay (control.c) ---- */
void control_relay_frame(uint32_t conn, const uint8_t *frame, size_t n);
void control_relay_closed(uint32_t conn);
void control_relay_reset(void);
void control_relay_restored(void);
bool control_from_agent(const struct sockaddr *a); /* the assistant's session comes from this host */
bool control_relay_active(void); /* an app is connected over the relay */

/* ---- TLS helpers (tls.c) ---- */
typedef struct ssl_st SSL;
struct url {
	char host[128];
	int port;
	char path[128]; /* base path without trailing slash, may be empty */
};
int url_parse(const char *s, struct url *u);
void tls_recv_timeout(int fd, int64_t ms);
SSL *tls_open(const char *host, int port, int timeout_ms, int *fd, int *line); /* over whichever line works */
void tls_close(SSL *ssl, int fd);
int tls_write_all(SSL *ssl, const void *buf, size_t n);
char *relay_token(void); /* state_dir/relay.token, created on first use */

/* ---- relay WebSocket (relay.c) ---- */
int relay_init(void);
void relay_tick(int64_t now);
int64_t relay_next_deadline(void);
int relay_send(uint32_t conn, const uint8_t *frame, size_t n);
void relay_close_conn(uint32_t conn);
bool relay_connected(void);
void relay_retry(void);        /* a line has come back */
void relay_check(int line); /* it went quiet elsewhere: is this connection dead too? */

/* ---- push (push.c) ---- */
int push_init(void);
void push_incoming_call(struct device *d, const char *call_id, const char *from, const char *name);
void push_incoming_message(struct device *d, uint64_t seq, const char *from, const char *body, int64_t t);
void push_missed_call(struct device *d, const char *call_id, const char *from, int64_t t);
void push_assistant(struct device *d, const char *id, const char *title, const char *body, bool question, int number);
int push_test(struct device *d, bool voip);

/* ---- codec helpers (media.c) ---- */
uint8_t pcm_to_ulaw(int16_t s);
int16_t ulaw_to_pcm(uint8_t u);

/* ---- sip helpers exposed for selftest ---- */
struct sipmsg {
	bool request;
	char method[16];
	char uri[256];
	int status;
	char reason[64];
	struct { char *name; char *value; } h[64];
	int nh;
	char *body;
	size_t body_len;
};
int sip_parse(char *data, size_t len, struct sipmsg *m);
const char *sip_hdr(const struct sipmsg *m, const char *name);
int sip_param(const char *hdr, const char *name, char *out, size_t n);
void sip_digest_response(const char *user, const char *realm, const char *pass, const char *method,
                         const char *uri, const char *nonce, const char *qop, const char *nc,
                         const char *cnonce, char out[33]);

#endif
