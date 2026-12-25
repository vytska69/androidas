/* SPDX-License-Identifier: GPL-2.0-or-later */

/* The decompressors and digests the Swift side uses. Every function takes
 * untrusted bytes, never reads or writes outside the given buffers, and
 * reports damage by its result. */
#ifndef CFIRMWARE_H
#define CFIRMWARE_H

#include <stddef.h>
#include <stdint.h>

/* --- streams --------------------------------------------------------------- */

typedef enum {
	fw_format_deflate = 0, /* raw deflate, as in a ZIP */
	fw_format_gzip = 1, /* checksum verified */
	fw_format_xz = 2, /* checksum verified (CRC32, CRC64) */
	fw_format_zstd = 3,
	fw_format_brotli = 4,
} fw_format;

typedef struct fw_stream fw_stream;

/* NULL when memory is short. */
fw_stream *fw_stream_new(fw_format format);
void fw_stream_free(fw_stream *stream);
/* 1: the end of the stream, 0: go on, -1: damaged data, -2: out of memory or a
 * window above the limit. The two counts say what was consumed and produced. */
int fw_stream_run(fw_stream *stream, const uint8_t *input, size_t input_size, size_t *consumed,
		  uint8_t *output, size_t output_size, size_t *produced);
/* A second stream in the same state, NULL where the format cannot do it. */
fw_stream *fw_stream_copy(fw_stream *stream);

/* --- whole blocks ---------------------------------------------------------- */

/* Each returns the bytes produced, or -1 for damaged data or data that does not
 * fit. With `partial`, a full output buffer ends the work successfully. */
long fw_xz_block(const uint8_t *input, size_t input_size, uint8_t *output, size_t output_size);
long fw_bzip2_block(const uint8_t *input, size_t input_size, uint8_t *output, size_t output_size);
long fw_zstd_block(const uint8_t *input, size_t input_size, uint8_t *output, size_t output_size,
		   int partial);
long fw_deflate_block(const uint8_t *input, size_t input_size, uint8_t *output, size_t output_size,
		      int partial);
/* LZMA as EROFS stores it, always up to a full output buffer. */
long fw_microlzma_block(const uint8_t *input, size_t input_size, uint8_t *output,
			size_t output_size);
/* An LZ4 block. `history` bytes before `output` belong to the same buffer and
 * hold what was unpacked before. */
long fw_lz4_block(const uint8_t *input, size_t input_size, uint8_t *output, size_t output_size,
		  size_t history, int partial);

/* --- digests --------------------------------------------------------------- */

typedef struct fw_digest fw_digest;
fw_digest *fw_sha256_new(void);
fw_digest *fw_md5_new(void);
void fw_digest_update(fw_digest *digest, const void *data, size_t size);
/* Writes 32 (SHA-256) or 16 (MD5) bytes and frees the digest. */
void fw_digest_finish(fw_digest *digest, uint8_t *output);
void fw_digest_free(fw_digest *digest);

uint32_t fw_crc32(uint32_t crc, const void *data, size_t size);
uint32_t fw_xxh32(const uint8_t *data, size_t size);
int fw_is_zero(const void *data, size_t size);

/* Makes `target`, which must not be there, a copy of `source` that shares its
 * blocks until one of them is written. 0 on success, -1 where the file system
 * cannot; nothing is left then. */
int fw_clone_file(const char *source, const char *target);

/* --- SELinux policy -------------------------------------------------------- */

/* A CIL file; the name appears in the compiler's messages only. */
typedef struct {
	const char *name;
	const uint8_t *data;
	size_t size;
} fw_text;

/* The binary policy of the files in this order, byte for byte what Android's
 * secilc writes with the options its init uses. 0 on success, and then the
 * caller frees the policy. Unlike the rest of this header it ends the process
 * when memory is short, as the compiler does. */
int fw_policy_compile(const fw_text *texts, size_t count, int version, uint8_t **policy,
		      size_t *size);

#endif
