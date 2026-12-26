/* hedy-gateway: media bridge between the app (protocol §3) and the PBX (RTP with L16 at 16 kHz or PCMU at 8 kHz). */
#include "gw.h"

#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <opus.h>

/* Jitter buffer app -> PBX: starts at JB_DELAY_MS and follows the network up
 * to JB_MAX_FRAMES (see jb_put and pbx_frame). */
#define JB_SLOTS 32
#define JB_DELAY_MS 40
#define JB_MIN_FRAMES (JB_DELAY_MS / FRAME_MS)
#define JB_MAX_FRAMES 16 /* 320 ms: Wi-Fi from the iPhone was seen 280 ms late */
#define JB_WINDOW 150 /* 3 s: a shrink step needs this long with slack */
#define APP_KEEPALIVE_MS 200 /* the app fails over after 600 ms of silence */
#define MAX_OPUS 400
#define APP_BITRATE 20000
#define APP_BITRATE_LOW 10000
/* At 16 kHz, without FEC, which the app cannot use: it would take a fifth of the bits, and at 20 kbit/s Opus gives up
 * all sound above 6 kHz for it. Below 12 kbit/s it gives up everything above 4 kHz. */
#define APP_BITRATE_WIDE 24000
#define APP_BITRATE_WIDE_LOW 12000
#define LOW_FOR_MS 20000
#define APP_FRAME (MEDIA_RATE / 1000 * FRAME_MS) /* timestamp units per frame (320) */
#define NARROW 8000 /* PCMU */
#define WIDE 16000  /* L16 */
#define SAMPLES(rate) ((rate) / 1000 * FRAME_MS)
#define MAX_SAMPLES SAMPLES(WIDE)
#define TE_FRAME SAMPLES(8000) /* telephone-event/8000, whatever the audio's rate */

struct jb_slot {
	bool have;
	uint32_t idx;
	uint16_t len;
	uint8_t data[MAX_OPUS];
};

static struct {
	bool on;
	uint32_t session;
	uint8_t key[32];
	/* app side */
	struct sockaddr_storage app;
	socklen_t applen;
	bool have_app;
	bool app_via_turn;
	char app_str[64];
	uint32_t tx_seq;
	uint32_t rx_max;
	uint64_t rx_win;
	bool rx_any;
	uint32_t tx_ts;
	OpusEncoder *enc; /* at the rate of what the PBX sends */
	OpusDecoder *dec; /* at the rate of what it is sent */
	int enc_rate, dec_rate;
	/* jitter buffer app -> PBX */
	struct jb_slot jb[JB_SLOTS];
	bool jb_started;
	uint32_t play_idx, newest_idx;
	unsigned late_run; /* consecutive late frames */
	int misses;
	/* Slots played as concealment (PLC or silence), by frame index: a late
	 * run may still be played in their place. */
	bool concealed[JB_SLOTS];
	uint32_t concealed_idx[JB_SLOTS];
	int window_ticks, window_min; /* fewest frames waiting over the window */
	bool shrinking;
	int shrink_wait;
	int64_t next_tick;
	/* PBX side */
	struct sockaddr_storage pbx;
	socklen_t pbxlen;
	bool have_pbx, pbx_on;
	uint16_t rtp_seq;
	uint32_t rtp_ts, ssrc;
	/* The PBX's stream as received: its RTP timestamps place frames in time */
	bool pbx_rx_valid;
	uint32_t pbx_rx_ssrc, pbx_rx_ts;
	uint16_t pbx_rx_seq;
	int te_pt;
	int l16_pt; /* the PBX's payload type for L16/16000, <0: PCMU */
	/* DTMF (RFC 4733) */
	char dtmf[64];
	int dtmf_len, dtmf_pos;
	int dtmf_step; /* packets sent for the current digit; <0: gap */
	uint32_t dtmf_ts;
	/* stats */
	unsigned app_rx, app_tx, pbx_rx, pbx_tx, plc, fec, late, bad, dup;
	unsigned stretched, shrunk, peak_wait;
	unsigned pbx_gaps, pbx_gap_max_ms; /* pauses in the PBX's stream (DTX, announcements) */
	/* Diagnostics: with /tmp/hedy-capture present when a call starts, the PBX's
	 * audio (s16le) and one line per packet (arrival ms, RTP seq, ts, SSRC, bytes, sample rate). */
	FILE *cap_pcm, *cap_log;
	int64_t cap_t0;
	int64_t last_app; /* last authenticated packet from the app */
	int64_t last_to_app; /* last packet of any kind sent to the app */
	uint32_t keepalive_id;
	int bitrate;
	int64_t next_rate, low_until;
} M;

static int media_fd = -1, rtp_fd = -1;

/* ---- G.711 mu-law ---- */
uint8_t pcm_to_ulaw(int16_t pcm)
{
	int s = pcm, sign = 0;
	if (s < 0) {
		s = -s;
		sign = 0x80;
	}
	if (s > 32635)
		s = 32635;
	s += 0x84;
	int exp = 7;
	for (int mask = 0x4000; !(s & mask) && exp > 0; mask >>= 1)
		exp--;
	int mant = (s >> (exp + 3)) & 0x0f;
	return (uint8_t)~(sign | exp << 4 | mant);
}

int16_t ulaw_to_pcm(uint8_t u)
{
	u = (uint8_t)~u;
	int t = ((u & 0x0f) << 3) + 0x84;
	t <<= (u & 0x70) >> 4;
	return (int16_t)((u & 0x80) ? 0x84 - t : t - 0x84);
}

/* ---- Opus, at the sample rate of the PBX's codec ---- */

static int target_bitrate(int64_t now)
{
	if (M.enc_rate == WIDE)
		return now < M.low_until ? APP_BITRATE_WIDE_LOW : APP_BITRATE_WIDE;
	return now < M.low_until ? APP_BITRATE_LOW : APP_BITRATE;
}

static bool encoder_rate(int rate)
{
	if (rate == M.enc_rate)
		return true;
	int err;
	OpusEncoder *enc = opus_encoder_create(rate, 1, OPUS_APPLICATION_VOIP, &err);
	if (!enc)
		return false;
	if (M.enc)
		opus_encoder_destroy(M.enc);
	M.enc = enc;
	M.enc_rate = rate;
	M.bitrate = target_bitrate(now_ms());
	opus_encoder_ctl(enc, OPUS_SET_BITRATE(M.bitrate));
	opus_encoder_ctl(enc, OPUS_SET_INBAND_FEC(rate == NARROW));
	opus_encoder_ctl(enc, OPUS_SET_PACKET_LOSS_PERC(10));
	opus_encoder_ctl(enc, OPUS_SET_COMPLEXITY(5));
	return true;
}

static bool decoder_rate(int rate)
{
	if (rate == M.dec_rate)
		return true;
	int err;
	OpusDecoder *dec = opus_decoder_create(rate, 1, &err);
	if (!dec)
		return false;
	if (M.dec)
		opus_decoder_destroy(M.dec);
	M.dec = dec;
	M.dec_rate = rate;
	return true;
}

/* ---- app side ---- */

static bool replay_check(uint32_t seq)
{
	if (!M.rx_any)
		return true;
	if (seq > M.rx_max)
		return true;
	uint32_t d = M.rx_max - seq;
	if (d >= 64)
		return false;
	return !(M.rx_win & (1ULL << d));
}

static void replay_mark(uint32_t seq)
{
	if (!M.rx_any) {
		M.rx_any = true;
		M.rx_max = seq;
		M.rx_win = 1;
		return;
	}
	if (seq > M.rx_max) {
		uint32_t d = seq - M.rx_max;
		M.rx_win = d >= 64 ? 1 : (M.rx_win << d) | 1;
		M.rx_max = seq;
	} else {
		M.rx_win |= 1ULL << (M.rx_max - seq);
	}
}

static void app_send(uint8_t type, const uint8_t *pt, size_t pl)
{
	if (!M.have_app || pl > 1200)
		return;
	uint8_t pkt[9 + 1200 + 16], nonce[12];
	uint32_t seq = ++M.tx_seq;
	pkt[0] = type;
	pkt[1] = (uint8_t)(M.session >> 24);
	pkt[2] = (uint8_t)(M.session >> 16);
	pkt[3] = (uint8_t)(M.session >> 8);
	pkt[4] = (uint8_t)M.session;
	pkt[5] = (uint8_t)(seq >> 24);
	pkt[6] = (uint8_t)(seq >> 16);
	pkt[7] = (uint8_t)(seq >> 8);
	pkt[8] = (uint8_t)seq;
	media_nonce(1, seq, nonce);
	int cl = aead_seal(M.key, nonce, pkt, 9, pt, pl, pkt + 9);
	if (cl < 0)
		return;
	M.last_to_app = now_ms();
	if (M.app_via_turn) {
		turn_send(pkt, 9 + (size_t)cl);
		if (type == 1)
			M.app_tx++;
	} else if (sendto(media_fd, pkt, 9 + (size_t)cl, 0, (struct sockaddr *)&M.app, M.applen) > 0 && type == 1) {
		M.app_tx++;
	}
}

static void jb_window_reset(void)
{
	M.window_ticks = 0;
	M.window_min = INT32_MAX;
}

/* Frame idx arrived after playout passed it. Wi-Fi stalls deliver a run of
 * frames late and together, by when their slots were concealed: if every
 * slot from idx on was, play the run after all. The delay grows by its
 * length, so the next stall of that size is absorbed. A late frame whose
 * neighbours did play (reordering) is dropped: replaying would repeat them. */
static bool jb_step_back(uint32_t idx)
{
	uint32_t behind = M.play_idx - idx;
	int32_t waiting = (int32_t)(M.newest_idx - M.play_idx) + 1;
	if (waiting < 0)
		waiting = 0;
	if (behind == 0 || (int32_t)behind + waiting > JB_MAX_FRAMES)
		return false;
	for (uint32_t i = idx; i != M.play_idx; i++)
		if (!M.concealed[i % JB_SLOTS] || M.concealed_idx[i % JB_SLOTS] != i)
			return false;
	for (uint32_t i = idx; i != M.play_idx; i++)
		M.concealed[i % JB_SLOTS] = false;
	M.play_idx = idx;
	M.misses = 0;
	M.stretched++;
	M.shrinking = false;
	jb_window_reset();
	return true;
}

static void jb_concealed(uint32_t idx, bool concealed)
{
	M.concealed[idx % JB_SLOTS] = concealed;
	M.concealed_idx[idx % JB_SLOTS] = idx;
}

/* Below about -40 dBFS: skipping the frame is not heard. */
static bool pcm_quiet(const int16_t *pcm, int n)
{
	int64_t sum = 0;
	for (int i = 0; i < n; i++)
		sum += (int64_t)pcm[i] * pcm[i];
	return n <= 0 || sum / n < 330 * 330;
}

static void jb_put(uint32_t ts, const uint8_t *opus, size_t len)
{
	if (len == 0 || len > MAX_OPUS)
		return;
	uint32_t idx = ts / APP_FRAME;
	if (!M.jb_started) {
		M.jb_started = true;
		M.play_idx = idx;
		M.newest_idx = idx;
		M.next_tick = now_ms() + JB_DELAY_MS;
		jb_window_reset();
	}
	if ((int32_t)(idx - M.play_idx) < 0 && jb_step_back(idx)) {
		M.late_run = 0;
	} else if ((int32_t)(idx - M.play_idx) < 0) {
		M.late++;
		/* The app's clock fell behind ours: it paused (iOS restarting its audio
		 * while answering on the lock screen, a stalled network) and continued
		 * its timestamps. A few late frames in a row: follow it again instead of
		 * dropping everything from now on. */
		if (++M.late_run < 3)
			return;
		memset(M.jb, 0, sizeof M.jb);
		M.play_idx = idx - JB_DELAY_MS / FRAME_MS;
		M.newest_idx = idx;
	}
	M.late_run = 0;
	if ((int32_t)(idx - M.newest_idx) > 0)
		M.newest_idx = idx;
	struct jb_slot *s = &M.jb[idx % JB_SLOTS];
	s->have = true;
	s->idx = idx;
	s->len = (uint16_t)len;
	memcpy(s->data, opus, len);
}

/* One packet from the app, received directly or through the TURN channel. */
static void media_packet(uint8_t *pkt, size_t n, const struct sockaddr *from, socklen_t len, bool via_turn)
{
	uint8_t pt[1500], nonce[12];
	if (!M.on || n < 9 + 16 || n > sizeof pt)
		return;
	uint32_t session = (uint32_t)pkt[1] << 24 | (uint32_t)pkt[2] << 16 | (uint32_t)pkt[3] << 8 | pkt[4];
	uint32_t seq = (uint32_t)pkt[5] << 24 | (uint32_t)pkt[6] << 16 | (uint32_t)pkt[7] << 8 | pkt[8];
	if (session != M.session || seq == 0) {
		M.bad++;
		return;
	}
	if (!replay_check(seq)) { /* the copy that came over the other line */
		M.dup++;
		return;
	}
	media_nonce(0, seq, nonce);
	int pl = aead_open(M.key, nonce, pkt, 9, pkt + 9, n - 9, pt);
	if (pl < 0) {
		M.bad++;
		return;
	}
	replay_mark(seq);
	M.last_app = now_ms();
	/* Latch: audio goes wherever the app last sent audio from (its active path);
	 * a probe only latches while nothing else has. */
	bool same = M.have_app && M.app_via_turn == via_turn &&
	            (via_turn || addr_equal(from, (struct sockaddr *)&M.app));
	if (!same && (pkt[0] == 0x01 || !M.have_app)) {
		M.app_via_turn = via_turn;
		if (!via_turn) {
			memcpy(&M.app, from, len);
			M.applen = len;
			addr_str(from, M.app_str, sizeof M.app_str);
		} else {
			snprintf(M.app_str, sizeof M.app_str, "relay");
		}
		M.have_app = true;
		logm("media path now %s", M.app_str);
	}
	switch (pkt[0]) {
	case 0x01:
		if (pl >= 5) {
			uint32_t ts = (uint32_t)pt[0] << 24 | (uint32_t)pt[1] << 16 | (uint32_t)pt[2] << 8 | pt[3];
			M.app_rx++;
			jb_put(ts, pt + 5, (size_t)pl - 5);
		}
		break;
	case 0x02: {
		/* Answer a probe on the path it came from, whatever the latch says. */
		struct sockaddr_storage saved = M.app;
		socklen_t savedlen = M.applen;
		bool saved_turn = M.app_via_turn, saved_have = M.have_app;
		M.app_via_turn = via_turn;
		if (!via_turn) {
			memcpy(&M.app, from, len);
			M.applen = len;
		}
		M.have_app = true;
		app_send(0x03, pt, (size_t)pl);
		M.app = saved;
		M.applen = savedlen;
		M.app_via_turn = saved_turn;
		M.have_app = saved_have;
		break;
	}
	default:
		break;
	}
}

static void on_media(int fd, short rev, void *arg)
{
	(void)rev;
	(void)arg;
	for (int burst = 0; burst < 32; burst++) {
		uint8_t pkt[1500];
		struct sockaddr_storage ss;
		socklen_t len = sizeof ss;
		ssize_t n = recvfrom(fd, pkt, sizeof pkt, 0, (struct sockaddr *)&ss, &len);
		if (n < 0)
			return;
		media_packet(pkt, (size_t)n, (struct sockaddr *)&ss, len, false);
	}
}

void media_from_turn(const uint8_t *pkt, size_t n)
{
	uint8_t copy[1500];
	if (n > sizeof copy)
		return;
	memcpy(copy, pkt, n);
	media_packet(copy, n, NULL, 0, true);
}

/* ---- PBX side ---- */

static void rtp_send(uint8_t pt, bool marker, uint32_t ts, const uint8_t *payload, size_t len)
{
	if (!M.have_pbx)
		return;
	uint8_t pkt[12 + 2 * MAX_SAMPLES];
	if (len > sizeof pkt - 12)
		return;
	pkt[0] = 0x80;
	pkt[1] = (uint8_t)((marker ? 0x80 : 0) | (pt & 0x7f));
	uint16_t seq = M.rtp_seq++;
	pkt[2] = (uint8_t)(seq >> 8);
	pkt[3] = (uint8_t)seq;
	pkt[4] = (uint8_t)(ts >> 24);
	pkt[5] = (uint8_t)(ts >> 16);
	pkt[6] = (uint8_t)(ts >> 8);
	pkt[7] = (uint8_t)ts;
	pkt[8] = (uint8_t)(M.ssrc >> 24);
	pkt[9] = (uint8_t)(M.ssrc >> 16);
	pkt[10] = (uint8_t)(M.ssrc >> 8);
	pkt[11] = (uint8_t)M.ssrc;
	memcpy(pkt + 12, payload, len);
	if (sendto(rtp_fd, pkt, 12 + len, 0, (struct sockaddr *)&M.pbx, M.pbxlen) > 0)
		M.pbx_tx++;
}

/* Sample rate of a payload type, 0 if it is not audio. A PBX that has agreed to both codecs may send either.
 * It should use the number of our offer, and some use that of their answer. */
static int rtp_rate(int pt)
{
	if (pt == 0)
		return NARROW;
	if (M.have_pbx && (M.l16_pt < 0 || pt == M.te_pt))
		return 0;
	return pt == L16_PT || (M.have_pbx && pt == M.l16_pt) ? WIDE : 0;
}

static void on_rtp(int fd, short rev, void *arg)
{
	(void)rev;
	(void)arg;
	for (int burst = 0; burst < 32; burst++) {
		uint8_t pkt[1500];
		struct sockaddr_storage ss;
		socklen_t len = sizeof ss;
		ssize_t n = recvfrom(fd, pkt, sizeof pkt, 0, (struct sockaddr *)&ss, &len);
		if (n < 0)
			return;
		if (!M.on || n < 12 || (pkt[0] >> 6) != 2)
			continue;
		/* Only from the PBX host. */
		if (M.have_pbx && !addr_same_host((struct sockaddr *)&ss, (struct sockaddr *)&M.pbx))
			continue;
		if (M.have_pbx && !addr_equal((struct sockaddr *)&ss, (struct sockaddr *)&M.pbx)) {
			memcpy(&M.pbx, &ss, len); /* symmetric RTP */
			M.pbxlen = len;
		}
		size_t off = 12 + (size_t)(pkt[0] & 0x0f) * 4;
		if (pkt[0] & 0x10) {
			if ((size_t)n < off + 4)
				continue;
			off += 4 + (size_t)((pkt[off + 2] << 8) | pkt[off + 3]) * 4;
		}
		if ((size_t)n <= off)
			continue;
		size_t plen = (size_t)n - off;
		if (pkt[0] & 0x20) {
			uint8_t pad = pkt[n - 1];
			if (pad >= plen)
				continue;
			plen -= pad;
		}
		int rate = rtp_rate(pkt[1] & 0x7f);
		if (!rate)
			continue; /* telephone-event or comfort noise from the PBX: ignore */
		if (rate != M.enc_rate) { /* its timestamps count differently from here on */
			if (!encoder_rate(rate))
				continue;
			M.pbx_rx_valid = false;
		}
		uint32_t frame = (uint32_t)SAMPLES(rate);
		uint16_t seq = (uint16_t)(pkt[2] << 8 | pkt[3]);
		uint32_t rts = (uint32_t)pkt[4] << 24 | (uint32_t)pkt[5] << 16 | (uint32_t)pkt[6] << 8 | pkt[7];
		uint32_t ssrc = (uint32_t)pkt[8] << 24 | (uint32_t)pkt[9] << 16 | (uint32_t)pkt[10] << 8 | pkt[11];
		/* Frames to advance the app's timestamp by. A stream that pauses
		 * (announcements, silence suppression) jumps its RTP timestamp; the
		 * app must see the pause too, or everything after it reaches its
		 * playout late. */
		uint32_t step = 1;
		if (M.pbx_rx_valid && ssrc == M.pbx_rx_ssrc) {
			if (seq == M.pbx_rx_seq)
				continue; /* duplicate */
			int32_t d = (int32_t)(rts - M.pbx_rx_ts);
			uint32_t frames = d > 0 ? ((uint32_t)d + frame / 2) / frame : 0;
			if (frames > 1 && frames <= 15000) { /* up to 5 min; else a restart */
				step = frames;
				M.pbx_gaps++;
				if ((frames - 1) * FRAME_MS > M.pbx_gap_max_ms)
					M.pbx_gap_max_ms = (frames - 1) * FRAME_MS;
			}
		}
		M.pbx_rx_valid = true;
		M.pbx_rx_ssrc = ssrc;
		M.pbx_rx_ts = rts;
		M.pbx_rx_seq = seq;
		M.pbx_rx++;
		if (M.cap_log)
			fprintf(M.cap_log, "%lld %u %u %u %zu %d\n", (long long)(now_ms() - M.cap_t0), seq, rts, ssrc, plen, rate);
		int16_t pcm[960];
		size_t samples = rate == WIDE ? plen / 2 : plen;
		if (samples > 960)
			samples = 960;
		for (size_t i = 0; i < samples; i++)
			pcm[i] = rate == WIDE ? (int16_t)(pkt[off + 2 * i] << 8 | pkt[off + 2 * i + 1]) : ulaw_to_pcm(pkt[off + i]);
		if (M.cap_pcm)
			fwrite(pcm, sizeof pcm[0], samples, M.cap_pcm);
		/* Opus frames must be 2.5/5/10/20/40/60 ms; the PBX uses 20 ms. */
		if (samples != frame || !M.have_app)
			continue;
		uint8_t out[5 + MAX_OPUS];
		int ol = opus_encode(M.enc, pcm, (int)frame, out + 5, MAX_OPUS);
		if (ol < 0)
			continue;
		M.tx_ts += step * APP_FRAME;
		out[0] = (uint8_t)(M.tx_ts >> 24);
		out[1] = (uint8_t)(M.tx_ts >> 16);
		out[2] = (uint8_t)(M.tx_ts >> 8);
		out[3] = (uint8_t)M.tx_ts;
		out[4] = 0;
		app_send(0x01, out, 5 + (size_t)ol);
	}
}

static int dtmf_code(char c)
{
	if (c >= '0' && c <= '9') return c - '0';
	if (c == '*') return 10;
	if (c == '#') return 11;
	if (c >= 'A' && c <= 'D') return 12 + c - 'A';
	return -1;
}

/* One 20 ms tick toward the PBX: DTMF event or decoded audio. */
static void pbx_frame(void)
{
	int samples = SAMPLES(M.dec_rate);
	if (M.dtmf_pos < M.dtmf_len) {
		int code = dtmf_code(M.dtmf[M.dtmf_pos]);
		if (code < 0) {
			M.dtmf_pos++;
		} else if (M.dtmf_step >= 0 && M.te_pt > 0) {
			/* 5 packets of 20 ms, then 3 end packets. With L16 it takes 8: Asterisk counts the duration
			 * at the rate of the audio, so as half of what it is, and below 80 ms it makes up a key of its own. */
			int steps = M.dec_rate == WIDE ? 8 : 5;
			if (M.dtmf_step == 0)
				M.dtmf_ts = M.rtp_ts;
			bool end = M.dtmf_step >= steps;
			uint16_t dur = (uint16_t)((end ? steps : M.dtmf_step + 1) * TE_FRAME);
			uint8_t ev[4] = { (uint8_t)code, (uint8_t)((end ? 0x80 : 0) | 10), (uint8_t)(dur >> 8), (uint8_t)dur };
			rtp_send((uint8_t)M.te_pt, M.dtmf_step == 0, M.dtmf_ts, ev, 4);
			M.rtp_ts += (uint32_t)samples;
			/* The key is heard instead of the app's frame, not before it: that would delay all that follows. */
			if (M.jb_started && (int32_t)(M.newest_idx - M.play_idx) >= 0) {
				M.jb[M.play_idx % JB_SLOTS].have = false;
				jb_concealed(M.play_idx, false);
				M.play_idx++;
			}
			if (++M.dtmf_step >= steps + 3)
				M.dtmf_step = -3; /* 60 ms gap */
			return;
		} else if (M.dtmf_step < 0 && ++M.dtmf_step == 0) {
			M.dtmf_pos++;
		}
		if (M.te_pt <= 0)
			M.dtmf_pos = M.dtmf_len;
	}

	int16_t pcm[MAX_SAMPLES];
	int got = 0;
	if (M.jb_started) {
		if ((int32_t)(M.newest_idx - M.play_idx) > JB_MAX_FRAMES + 4) {
			M.play_idx = M.newest_idx - JB_MIN_FRAMES; /* far too far behind: catch up */
		}
		int32_t waiting = (int32_t)(M.newest_idx - M.play_idx);
		if (waiting > (int32_t)M.peak_wait)
			M.peak_wait = (unsigned)waiting;
		struct jb_slot *s = &M.jb[M.play_idx % JB_SLOTS], *nx = &M.jb[(M.play_idx + 1) % JB_SLOTS];
		if (s->have && s->idx == M.play_idx) {
			got = opus_decode(M.dec, s->data, s->len, pcm, samples, 0);
			s->have = false;
			M.misses = 0;
			jb_concealed(M.play_idx, false);
			/* Shrinking: skip this frame for the next one if it is quiet (or
			 * none has been for 2 s); 20 ms less delay. */
			if (M.shrinking && got == samples && nx->have && nx->idx == M.play_idx + 1 &&
			    (pcm_quiet(pcm, got) || ++M.shrink_wait >= 100)) {
				got = opus_decode(M.dec, nx->data, nx->len, pcm, samples, 0);
				nx->have = false;
				M.play_idx++;
				jb_concealed(M.play_idx, false);
				M.shrunk++;
				M.shrinking = false;
			}
		} else if (nx->have && nx->idx == M.play_idx + 1) {
			got = opus_decode(M.dec, nx->data, nx->len, pcm, samples, 1);
			M.fec++;
			jb_concealed(M.play_idx, false); /* recovered: not to be replayed */
		} else {
			if (M.misses < 10) {
				got = opus_decode(M.dec, NULL, 0, pcm, samples, 0);
				M.misses++;
				M.plc++;
			}
			jb_concealed(M.play_idx, true);
		}
		M.play_idx++;
		/* A window in which more than the minimum always waited: shrink a step. */
		if (waiting < M.window_min)
			M.window_min = waiting;
		if (++M.window_ticks >= JB_WINDOW) {
			if (M.window_min > JB_MIN_FRAMES && !M.shrinking) {
				M.shrinking = true;
				M.shrink_wait = 0;
			}
			jb_window_reset();
		}
	}
	if (got != samples)
		memset(pcm, 0, sizeof pcm);
	uint8_t out[2 * MAX_SAMPLES];
	bool wide = M.dec_rate == WIDE;
	for (int i = 0; i < samples; i++) {
		if (wide) {
			out[2 * i] = (uint8_t)((uint16_t)pcm[i] >> 8);
			out[2 * i + 1] = (uint8_t)pcm[i];
		} else {
			out[i] = pcm_to_ulaw(pcm[i]);
		}
	}
	rtp_send(wide ? (uint8_t)M.l16_pt : 0, false, M.rtp_ts, out, (size_t)(wide ? 2 * samples : samples));
	M.rtp_ts += (uint32_t)samples;
}

/* The app takes 600 ms without a packet on its active path as a broken path.
 * Audio only flows while the PBX sends some (not while a call rings out, nor
 * through silence suppression), so keep the path heard with a probe; the app
 * answers it and the reply does not move the latch. */
static void app_keepalive(int64_t now)
{
	if (!M.on || !M.have_app || now - M.last_to_app < APP_KEEPALIVE_MS)
		return;
	uint8_t pt[12] = {0};
	uint32_t id = ++M.keepalive_id;
	pt[0] = (uint8_t)(id >> 24);
	pt[1] = (uint8_t)(id >> 16);
	pt[2] = (uint8_t)(id >> 8);
	pt[3] = (uint8_t)id;
	app_send(0x02, pt, sizeof pt);
	M.last_to_app = now; /* also when the send failed: no retry storm */
}

/* The line that is left may be a slow one that the assistant needs as well. */
static void app_bitrate(int64_t now)
{
	if (!M.on || now < M.next_rate)
		return;
	M.next_rate = now + 500;
	if (M.app_via_turn && turn_congested())
		M.low_until = now + LOW_FOR_MS;
	int rate = target_bitrate(now);
	if (rate != M.bitrate) {
		opus_encoder_ctl(M.enc, OPUS_SET_BITRATE(rate));
		M.bitrate = rate;
	}
}

void media_tick(int64_t now)
{
	app_keepalive(now);
	app_bitrate(now);
	if (!M.on || !M.pbx_on || !M.have_pbx)
		return;
	if (!M.next_tick)
		M.next_tick = now;
	int guard = 0;
	while (now >= M.next_tick && guard++ < 5) {
		pbx_frame();
		M.next_tick += FRAME_MS;
	}
	if (now >= M.next_tick)
		M.next_tick = now + FRAME_MS; /* stalled: do not burst */
}

int64_t media_next_deadline(void)
{
	int64_t keepalive = M.on && M.have_app ? M.last_to_app + APP_KEEPALIVE_MS : INT64_MAX;
	if (!M.on || !M.pbx_on || !M.have_pbx)
		return keepalive;
	int64_t frame = M.next_tick ? M.next_tick : now_ms();
	return frame < keepalive ? frame : keepalive;
}

int media_init(void)
{
	char host[128] = "";
	int control_port;
	if (cfg.media_host[0])
		snprintf(host, sizeof host, "%s", cfg.media_host);
	else if (cfg.control_listen[0] &&
	    parse_listener(cfg.control_listen, host, sizeof host, &control_port, 7788) < 0) {
		logm("invalid app listener address: %s", cfg.control_listen);
		return -1;
	}
	media_fd = open_udp(host, cfg.media_port);
	if (media_fd < 0) {
		logm("cannot bind media on %s port %d: %s", host[0] ? host : "*", cfg.media_port, strerror(errno));
		return -1;
	}
	rtp_fd = open_udp(sip_local_ip(), cfg.rtp_port);
	if (rtp_fd < 0) {
		logm("cannot bind RTP port %d: %s", cfg.rtp_port, strerror(errno));
		return -1;
	}
	mark_voice(media_fd);
	mark_voice(rtp_fd);
	loop_add(media_fd, POLLIN, on_media, NULL);
	loop_add(rtp_fd, POLLIN, on_rtp, NULL);
	return 0;
}

int media_call_start(void)
{
	media_call_stop();
	/* PCMU until the PBX has said that it takes L16. */
	M.l16_pt = -1;
	if (!encoder_rate(NARROW) || !decoder_rate(NARROW)) {
		media_call_stop();
		return -1;
	}
	do
		M.session = random_u32();
	while (!M.session);
	random_bytes(M.key, 32);
	M.tx_ts = random_u32();
	M.rtp_seq = (uint16_t)random_u32();
	M.rtp_ts = random_u32();
	M.ssrc = random_u32();
	M.last_app = now_ms();
	M.on = true;
	if (access("/tmp/hedy-capture", F_OK) == 0) {
		char path[96];
		long long t = (long long)time(NULL);
		snprintf(path, sizeof path, "/tmp/hedy-capture-%lld.pcm", t);
		M.cap_pcm = fopen(path, "wb");
		snprintf(path, sizeof path, "/tmp/hedy-capture-%lld.txt", t);
		M.cap_log = fopen(path, "w");
		M.cap_t0 = now_ms();
		logm("capturing the PBX's audio to /tmp/hedy-capture-%lld.*", t);
	}
	turn_call_start();
	return 0;
}

void media_call_stop(void)
{
	turn_call_stop();
	if (M.on)
		logm("media stats: app rx %u tx %u, pbx rx %u tx %u, fec %u plc %u late %u bad %u copies %u, jitter buffer stretched %u shrunk %u peak %u, pbx pauses %u (longest %u ms), pbx codec %s%s",
		     M.app_rx, M.app_tx, M.pbx_rx, M.pbx_tx, M.fec, M.plc, M.late, M.bad, M.dup, M.stretched, M.shrunk, M.peak_wait,
		     M.pbx_gaps, M.pbx_gap_max_ms, M.dec_rate == WIDE ? "L16/16000" : "PCMU/8000",
		     M.enc_rate == M.dec_rate ? "" : M.enc_rate == WIDE ? " (it sent L16)" : " (it sent PCMU)");
	if (M.enc)
		opus_encoder_destroy(M.enc);
	if (M.dec)
		opus_decoder_destroy(M.dec);
	if (M.cap_pcm)
		fclose(M.cap_pcm);
	if (M.cap_log)
		fclose(M.cap_log);
	memset(&M, 0, sizeof M);
}

void media_set_pbx(const char *ip, int port, int te_pt, int l16_pt)
{
	if (!M.on)
		return;
	if (resolve_addr(ip, port, SOCK_DGRAM, &M.pbx, &M.pbxlen) == 0) {
		M.have_pbx = true;
		M.te_pt = te_pt;
		int rate = l16_pt >= 0 ? WIDE : NARROW;
		if (rate != M.dec_rate) {
			if (decoder_rate(rate))
				M.ssrc = random_u32(); /* the timestamps count differently from here on (RFC 7160), and still upwards */
			else
				l16_pt = M.l16_pt;
		}
		M.l16_pt = l16_pt;
		if (rate != M.enc_rate && encoder_rate(rate)) /* what it will most likely send; else its first packet tells */
			M.pbx_rx_valid = false;
		dbg("PBX media %s:%d te=%d %s", ip, port, te_pt, l16_pt >= 0 ? "L16/16000" : "PCMU/8000");
	}
}

void media_pbx_enable(bool on)
{
	if (on && !M.pbx_on)
		M.next_tick = 0;
	M.pbx_on = on;
}

void media_dtmf(const char *digits)
{
	if (!M.on)
		return;
	if (M.dtmf_pos >= M.dtmf_len)
		M.dtmf_pos = M.dtmf_len = 0;
	for (; *digits && M.dtmf_len < (int)sizeof M.dtmf - 1; digits++)
		if (dtmf_code(*digits) >= 0)
			M.dtmf[M.dtmf_len++] = *digits;
}

uint32_t media_session(void)
{
	return M.session;
}

const uint8_t *media_key(void)
{
	return M.key;
}

int64_t media_last_app(void)
{
	return M.on ? M.last_app : 0;
}

int media_rtp_port(void)
{
	return cfg.rtp_port;
}

int media_selftest(void)
{
	int bad = 0;
	/* mu-law: round trip is idempotent after one quantisation */
	for (int v = -32768; v <= 32767; v += 7) {
		uint8_t u = pcm_to_ulaw((int16_t)v);
		if (ulaw_to_pcm(pcm_to_ulaw(ulaw_to_pcm(u))) != ulaw_to_pcm(u)) {
			fprintf(stderr, "ulaw: %d -> %02x -> %d -> %02x\n", v, u, ulaw_to_pcm(u), pcm_to_ulaw(ulaw_to_pcm(u)));
			bad++;
		}
	}
	if (pcm_to_ulaw(0) != 0xff || ulaw_to_pcm(0xff) != 0 || ulaw_to_pcm(0x00) != -32124 || ulaw_to_pcm(0x80) != 32124) {
		fprintf(stderr, "ulaw reference values: %02x %d %d %d\n", pcm_to_ulaw(0), ulaw_to_pcm(0xff), ulaw_to_pcm(0), ulaw_to_pcm(0x80));
		bad++;
	}
	/* replay window */
	memset(&M, 0, sizeof M);
	uint32_t order[] = { 5, 3, 7, 6, 70, 7, 6, 10 };
	bool expect[] = { true, true, true, true, true, false, false, true };
	for (size_t i = 0; i < sizeof order / sizeof *order; i++) {
		bool ok = replay_check(order[i]);
		if (ok != expect[i]) {
			fprintf(stderr, "replay: seq %u expected %d got %d\n", order[i], expect[i], ok);
			bad++;
		}
		if (ok)
			replay_mark(order[i]);
	}
	memset(&M, 0, sizeof M);
	return bad;
}
