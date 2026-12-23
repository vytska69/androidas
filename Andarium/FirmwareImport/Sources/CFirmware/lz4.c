/* SPDX-License-Identifier: GPL-2.0-or-later */

/* LZ4 blocks and XXH32, written from the published format descriptions. */
#include "cfirmware.h"

#include <string.h>

enum { minimum_match = 4 };

/* The rest of a length whose four bits were all set; -1 past the input. */
static int long_length(const uint8_t **at, const uint8_t *end, size_t *length)
{
	uint8_t byte;
	do {
		if (*at == end)
			return -1;
		byte = *(*at)++;
		*length += byte;
	} while (byte == 255);
	return 0;
}

long fw_lz4_block(const uint8_t *input, size_t input_size, uint8_t *output, size_t output_size,
		  size_t history, int partial)
{
	const uint8_t *at = input, *end = input + input_size;
	uint8_t *out = output, *out_end = output + output_size;

	while (at < end) {
		const uint8_t token = *at++;
		size_t literals = token >> 4;
		if (literals == 15 && long_length(&at, end, &literals) != 0)
			return -1;
		const size_t room = (size_t)(out_end - out);
		if (literals > room) {
			if (!partial || room > (size_t)(end - at))
				return -1;
			memcpy(out, at, room);
			return (long)output_size;
		}
		if (literals > (size_t)(end - at))
			return -1;
		memcpy(out, at, literals);
		out += literals;
		at += literals;
		/* A block ends with literals. */
		if (at == end)
			break;
		if (partial && out == out_end)
			break;
		if (end - at < 2)
			return -1;
		const size_t distance = (size_t)at[0] | (size_t)at[1] << 8;
		at += 2;
		if (distance == 0 || distance > (size_t)(out - output) + history)
			return -1;
		size_t match = token & 15;
		if (match == 15 && long_length(&at, end, &match) != 0)
			return -1;
		match += minimum_match;
		if (match > (size_t)(out_end - out)) {
			if (!partial)
				return -1;
			match = (size_t)(out_end - out);
		}
		const uint8_t *from = out - distance;
		if (distance >= match) {
			memcpy(out, from, match);
			out += match;
		} else {
			/* Overlapping: the bytes repeat. */
			while (match--)
				*out++ = *from++;
		}
		if (partial && out == out_end)
			break;
	}
	return (long)(out - output);
}

static uint32_t rotate(uint32_t value, int bits)
{
	return value << bits | value >> (32 - bits);
}

static uint32_t word(const uint8_t *at)
{
	return (uint32_t)at[0] | (uint32_t)at[1] << 8 | (uint32_t)at[2] << 16 | (uint32_t)at[3] << 24;
}

uint32_t fw_xxh32(const uint8_t *data, size_t size)
{
	static const uint32_t p1 = 2654435761U, p2 = 2246822519U, p3 = 3266489917U, p4 = 668265263U,
			      p5 = 374761393U;
	const uint8_t *at = data, *end = data + size;
	uint32_t hash;
	if (size >= 16) {
		uint32_t lanes[4] = {p1 + p2, p2, 0, 0U - p1};
		do {
			for (int lane = 0; lane < 4; ++lane, at += 4)
				lanes[lane] = rotate(lanes[lane] + word(at) * p2, 13) * p1;
		} while (end - at >= 16);
		hash = rotate(lanes[0], 1) + rotate(lanes[1], 7) + rotate(lanes[2], 12) +
		       rotate(lanes[3], 18);
	} else {
		hash = p5;
	}
	hash += (uint32_t)size;
	for (; end - at >= 4; at += 4)
		hash = rotate(hash + word(at) * p3, 17) * p4;
	for (; at < end; ++at)
		hash = rotate(hash + *at * p5, 11) * p1;
	hash = (hash ^ hash >> 15) * p2;
	hash = (hash ^ hash >> 13) * p3;
	return hash ^ hash >> 16;
}
