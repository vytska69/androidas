/* SPDX-License-Identifier: GPL-2.0-or-later */

/* SHA-256 and MD5: Apple's where there are Apple's, which use the processor's
 * instructions, otherwise plain C after FIPS 180-4 and RFC 1321. */
#include "cfirmware.h"

#include <stdlib.h>
#include <string.h>
#include <zlib.h>

#ifdef __APPLE__

#include <CommonCrypto/CommonDigest.h>

struct fw_digest {
	int md5;
	union {
		CC_SHA256_CTX sha256;
		CC_MD5_CTX md5;
	} state;
};

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static fw_digest *digest_new(int md5)
{
	fw_digest *digest = calloc(1, sizeof *digest);
	if (digest == NULL)
		return NULL;
	digest->md5 = md5;
	if (md5)
		CC_MD5_Init(&digest->state.md5);
	else
		CC_SHA256_Init(&digest->state.sha256);
	return digest;
}

void fw_digest_update(fw_digest *digest, const void *data, size_t size)
{
	const uint8_t *at = data;
	while (size > 0) {
		const CC_LONG part = size > 1U << 30 ? 1U << 30 : (CC_LONG)size;
		if (digest->md5)
			CC_MD5_Update(&digest->state.md5, at, part);
		else
			CC_SHA256_Update(&digest->state.sha256, at, part);
		at += part;
		size -= part;
	}
}

void fw_digest_finish(fw_digest *digest, uint8_t *output)
{
	if (digest->md5)
		CC_MD5_Final(output, &digest->state.md5);
	else
		CC_SHA256_Final(output, &digest->state.sha256);
	free(digest);
}

#pragma clang diagnostic pop

#else

struct fw_digest {
	int md5;
	uint32_t state[8];
	uint64_t total;
	size_t held;
	uint8_t block[64];
};

static uint32_t left(uint32_t value, unsigned bits)
{
	return value << bits | value >> (32 - bits);
}

static uint32_t right(uint32_t value, unsigned bits)
{
	return value >> bits | value << (32 - bits);
}

static void sha256_block(uint32_t state[8], const uint8_t *at)
{
	static const uint32_t constants[64] = {
		0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
		0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
		0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
		0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
		0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
		0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
		0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
		0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
		0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
		0xc67178f2};
	uint32_t words[64], v[8];
	for (int i = 0; i < 16; ++i)
		words[i] = (uint32_t)at[4 * i] << 24 | (uint32_t)at[4 * i + 1] << 16 |
			   (uint32_t)at[4 * i + 2] << 8 | at[4 * i + 3];
	for (int i = 16; i < 64; ++i) {
		const uint32_t a = words[i - 15], b = words[i - 2];
		words[i] = words[i - 16] + (right(a, 7) ^ right(a, 18) ^ a >> 3) + words[i - 7] +
			   (right(b, 17) ^ right(b, 19) ^ b >> 10);
	}
	memcpy(v, state, sizeof v);
	for (int i = 0; i < 64; ++i) {
		const uint32_t first = v[7] + (right(v[4], 6) ^ right(v[4], 11) ^ right(v[4], 25)) +
				       ((v[4] & v[5]) ^ (~v[4] & v[6])) + constants[i] + words[i];
		const uint32_t second = (right(v[0], 2) ^ right(v[0], 13) ^ right(v[0], 22)) +
					((v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]));
		memmove(v + 1, v, 7 * sizeof v[0]);
		v[4] += first;
		v[0] = first + second;
	}
	for (int i = 0; i < 8; ++i)
		state[i] += v[i];
}

static void md5_block(uint32_t state[4], const uint8_t *at)
{
	static const uint32_t constants[64] = {
		0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613,
		0xfd469501, 0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193,
		0xa679438e, 0x49b40821, 0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d,
		0x02441453, 0xd8a1e681, 0xe7d3fbc8, 0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
		0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a, 0xfffa3942, 0x8771f681, 0x6d9d6122,
		0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70, 0x289b7ec6, 0xeaa127fa,
		0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665, 0xf4292244,
		0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
		0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb,
		0xeb86d391};
	static const uint8_t shifts[16] = {7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21};
	uint32_t words[16], a = state[0], b = state[1], c = state[2], d = state[3];
	for (int i = 0; i < 16; ++i)
		words[i] = (uint32_t)at[4 * i] | (uint32_t)at[4 * i + 1] << 8 |
			   (uint32_t)at[4 * i + 2] << 16 | (uint32_t)at[4 * i + 3] << 24;
	for (int i = 0; i < 64; ++i) {
		uint32_t mixed;
		int from;
		if (i < 16) {
			mixed = (b & c) | (~b & d);
			from = i;
		} else if (i < 32) {
			mixed = (d & b) | (~d & c);
			from = (5 * i + 1) & 15;
		} else if (i < 48) {
			mixed = b ^ c ^ d;
			from = (3 * i + 5) & 15;
		} else {
			mixed = c ^ (b | ~d);
			from = (7 * i) & 15;
		}
		const uint32_t next = b + left(a + mixed + constants[i] + words[from],
					       shifts[(i / 16) * 4 + (i & 3)]);
		a = d;
		d = c;
		c = b;
		b = next;
	}
	state[0] += a;
	state[1] += b;
	state[2] += c;
	state[3] += d;
}

static fw_digest *digest_new(int md5)
{
	static const uint32_t sha256[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
					   0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
	static const uint32_t md5_start[8] = {0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476};
	fw_digest *digest = calloc(1, sizeof *digest);
	if (digest == NULL)
		return NULL;
	digest->md5 = md5;
	memcpy(digest->state, md5 ? md5_start : sha256, sizeof digest->state);
	return digest;
}

static void one_block(fw_digest *digest, const uint8_t *at)
{
	if (digest->md5)
		md5_block(digest->state, at);
	else
		sha256_block(digest->state, at);
}

void fw_digest_update(fw_digest *digest, const void *data, size_t size)
{
	const uint8_t *at = data;
	if (size == 0)
		return;
	digest->total += size;
	if (digest->held > 0) {
		size_t part = sizeof digest->block - digest->held;
		if (part > size)
			part = size;
		memcpy(digest->block + digest->held, at, part);
		digest->held += part;
		at += part;
		size -= part;
		if (digest->held < sizeof digest->block)
			return;
		one_block(digest, digest->block);
		digest->held = 0;
	}
	for (; size >= sizeof digest->block; at += 64, size -= 64)
		one_block(digest, at);
	memcpy(digest->block, at, size);
	digest->held = size;
}

void fw_digest_finish(fw_digest *digest, uint8_t *output)
{
	const uint64_t bits = digest->total * 8;
	digest->block[digest->held++] = 0x80;
	if (digest->held > 56) {
		memset(digest->block + digest->held, 0, 64 - digest->held);
		one_block(digest, digest->block);
		digest->held = 0;
	}
	memset(digest->block + digest->held, 0, 56 - digest->held);
	for (int i = 0; i < 8; ++i)
		digest->block[56 + i] = (uint8_t)(bits >> (digest->md5 ? 8 * i : 56 - 8 * i));
	one_block(digest, digest->block);
	const int words = digest->md5 ? 4 : 8;
	for (int i = 0; i < words * 4; ++i) {
		const int shift = digest->md5 ? 8 * (i & 3) : 24 - 8 * (i & 3);
		output[i] = (uint8_t)(digest->state[i / 4] >> shift);
	}
	free(digest);
}

#endif

fw_digest *fw_sha256_new(void)
{
	return digest_new(0);
}

fw_digest *fw_md5_new(void)
{
	return digest_new(1);
}

void fw_digest_free(fw_digest *digest)
{
	free(digest);
}

uint32_t fw_crc32(uint32_t crc, const void *data, size_t size)
{
	const uint8_t *at = data;
	uLong value = crc;
	while (size > 0) {
		const uInt part = size > 1U << 30 ? 1U << 30 : (uInt)size;
		value = crc32(value, at, part);
		at += part;
		size -= part;
	}
	return (uint32_t)value;
}

int fw_is_zero(const void *data, size_t size)
{
	const uint8_t *at = data;
	return size == 0 || (at[0] == 0 && memcmp(at, at + 1, size - 1) == 0);
}
