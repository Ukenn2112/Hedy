/* hedy-gateway: cryptographic primitives on OpenSSL 3. */
#include "gw.h"

#include <stdio.h>
#include <string.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>

int x25519_public(const uint8_t priv[32], uint8_t pub[32])
{
	EVP_PKEY *k = EVP_PKEY_new_raw_private_key(EVP_PKEY_X25519, NULL, priv, 32);
	size_t len = 32;
	int rc = k && EVP_PKEY_get_raw_public_key(k, pub, &len) == 1 && len == 32 ? 0 : -1;
	EVP_PKEY_free(k);
	return rc;
}

int x25519_keygen(uint8_t priv[32], uint8_t pub[32])
{
	random_bytes(priv, 32);
	return x25519_public(priv, pub);
}

int x25519_shared(const uint8_t priv[32], const uint8_t peer[32], uint8_t out[32])
{
	EVP_PKEY *k = EVP_PKEY_new_raw_private_key(EVP_PKEY_X25519, NULL, priv, 32);
	EVP_PKEY *p = EVP_PKEY_new_raw_public_key(EVP_PKEY_X25519, NULL, peer, 32);
	EVP_PKEY_CTX *c = k ? EVP_PKEY_CTX_new(k, NULL) : NULL;
	size_t len = 32;
	int rc = -1;
	if (c && p && EVP_PKEY_derive_init(c) == 1 && EVP_PKEY_derive_set_peer(c, p) == 1 &&
	    EVP_PKEY_derive(c, out, &len) == 1 && len == 32) {
		static const uint8_t zero[32];
		rc = CRYPTO_memcmp(out, zero, 32) ? 0 : -1;
	}
	EVP_PKEY_CTX_free(c);
	EVP_PKEY_free(p);
	EVP_PKEY_free(k);
	return rc;
}

void sha256(const void *d, size_t n, uint8_t out[32])
{
	unsigned len = 32;
	EVP_Digest(d, n, out, &len, EVP_sha256(), NULL);
}

void hmac_sha256(const uint8_t *key, size_t kl, const void *d, size_t n, uint8_t out[32])
{
	unsigned len = 32;
	HMAC(EVP_sha256(), key, (int)kl, d, n, out, &len);
}

void hkdf_extract(const uint8_t *salt, size_t sl, const uint8_t *ikm, size_t il, uint8_t prk[32])
{
	hmac_sha256(salt, sl, ikm, il, prk);
}

void hkdf_expand(const uint8_t prk[32], const uint8_t *info, size_t il, uint8_t *out, size_t len)
{
	uint8_t t[32], buf[32 + 256 + 1];
	size_t tl = 0, done = 0;
	for (uint8_t i = 1; done < len; i++) {
		size_t n = 0;
		memcpy(buf, t, tl);
		n += tl;
		memcpy(buf + n, info, il);
		n += il;
		buf[n++] = i;
		hmac_sha256(prk, 32, buf, n, t);
		tl = 32;
		size_t take = len - done < 32 ? len - done : 32;
		memcpy(out + done, t, take);
		done += take;
	}
}

static int aead(int enc, const uint8_t key[32], const uint8_t nonce[12], const uint8_t *aad, size_t al,
                const uint8_t *in, size_t il, uint8_t *out)
{
	EVP_CIPHER_CTX *c = EVP_CIPHER_CTX_new();
	int len = 0, total = -1;
	if (!c)
		return -1;
	if (EVP_CipherInit_ex(c, EVP_chacha20_poly1305(), NULL, NULL, NULL, enc) != 1 ||
	    EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_AEAD_SET_IVLEN, 12, NULL) != 1 ||
	    EVP_CipherInit_ex(c, NULL, NULL, key, nonce, enc) != 1)
		goto out;
	if (!enc) {
		if (il < 16)
			goto out;
		il -= 16;
		if (EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_AEAD_SET_TAG, 16, (void *)(in + il)) != 1)
			goto out;
	}
	if (al && EVP_CipherUpdate(c, NULL, &len, aad, (int)al) != 1)
		goto out;
	if (EVP_CipherUpdate(c, out, &len, in, (int)il) != 1)
		goto out;
	total = len;
	if (EVP_CipherFinal_ex(c, out + total, &len) != 1) {
		total = -1;
		goto out;
	}
	total += len;
	if (enc) {
		if (EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_AEAD_GET_TAG, 16, out + total) != 1) {
			total = -1;
			goto out;
		}
		total += 16;
	}
out:
	EVP_CIPHER_CTX_free(c);
	return total;
}

int aead_seal(const uint8_t key[32], const uint8_t nonce[12], const uint8_t *aad, size_t al,
              const uint8_t *pt, size_t pl, uint8_t *out)
{
	return aead(1, key, nonce, aad, al, pt, pl, out);
}

int aead_open(const uint8_t key[32], const uint8_t nonce[12], const uint8_t *aad, size_t al,
              const uint8_t *ct, size_t cl, uint8_t *out)
{
	return aead(0, key, nonce, aad, al, ct, cl, out);
}

void md5_hex(const char *s, char out[33])
{
	uint8_t d[16];
	unsigned len = 16;
	EVP_Digest(s, strlen(s), d, &len, EVP_md5(), NULL);
	hex_encode(d, 16, out);
}

bool ct_equal(const void *a, const void *b, size_t n)
{
	return CRYPTO_memcmp(a, b, n) == 0;
}

void hs_derive(const uint8_t psk[32], const uint8_t client_hello[HELLO_LEN], const uint8_t eph_s[32],
               const uint8_t rand_s[16], const uint8_t shared[32], struct hs_keys *k)
{
	uint8_t t[HELLO_LEN + 48];
	memcpy(t, client_hello, HELLO_LEN);
	memcpy(t + HELLO_LEN, eph_s, 32);
	memcpy(t + HELLO_LEN + 32, rand_s, 16);
	sha256(t, sizeof t, k->th);

	uint8_t prk[32], info[15 + 32], okm[96];
	hkdf_extract(psk, 32, shared, 32, prk);
	memcpy(info, "hedy v1 control", 15);
	memcpy(info + 15, k->th, 32);
	hkdf_expand(prk, info, sizeof info, okm, sizeof okm);
	memcpy(k->c2s, okm, 32);
	memcpy(k->s2c, okm + 32, 32);
	memcpy(k->confirm_key, okm + 64, 32);

	uint8_t m[6 + 32], mac[32];
	memcpy(m, "server", 6);
	memcpy(m + 6, k->th, 32);
	hmac_sha256(k->confirm_key, 32, m, sizeof m, mac);
	memcpy(k->confirm, mac, 16);
}

void control_nonce(uint64_t counter, uint8_t nonce[12])
{
	memset(nonce, 0, 4);
	for (int i = 0; i < 8; i++)
		nonce[4 + i] = (uint8_t)(counter >> (8 * i));
}

void media_nonce(uint32_t direction, uint32_t seq, uint8_t nonce[12])
{
	nonce[0] = (uint8_t)(direction >> 24);
	nonce[1] = (uint8_t)(direction >> 16);
	nonce[2] = (uint8_t)(direction >> 8);
	nonce[3] = (uint8_t)direction;
	memset(nonce + 4, 0, 4);
	nonce[8] = (uint8_t)(seq >> 24);
	nonce[9] = (uint8_t)(seq >> 16);
	nonce[10] = (uint8_t)(seq >> 8);
	nonce[11] = (uint8_t)seq;
}
