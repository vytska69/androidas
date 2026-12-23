/* SPDX-License-Identifier: GPL-2.0-or-later */

#include "cfirmware.h"

#include <bzlib.h>
#include <limits.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

#include <brotli/decode.h>

#include "third_party/xz/xz.h"
#include "third_party/zstd/zstd.h"

/* The largest window a stream may ask for: all a phone can spare. */
enum { window_log = 26 };

struct fw_stream {
	fw_format format;
	union {
		z_stream zlib;
		struct xz_dec *xz;
		ZSTD_DStream *zstd;
		BrotliDecoderState *brotli;
	} state;
	int ended;
};

static void xz_tables(void)
{
	xz_crc32_init();
	xz_crc64_init();
}

static void xz_prepare(void)
{
	static pthread_once_t once = PTHREAD_ONCE_INIT;
	pthread_once(&once, xz_tables);
}

fw_stream *fw_stream_new(fw_format format)
{
	fw_stream *stream = calloc(1, sizeof *stream);
	int good = 0;
	if (stream == NULL)
		return NULL;
	stream->format = format;
	switch (format) {
	case fw_format_deflate:
		good = inflateInit2(&stream->state.zlib, -15) == Z_OK;
		break;
	case fw_format_gzip:
		good = inflateInit2(&stream->state.zlib, 15 + 16) == Z_OK;
		break;
	case fw_format_xz:
		xz_prepare();
		stream->state.xz = xz_dec_init(XZ_DYNALLOC, 1U << window_log);
		good = stream->state.xz != NULL;
		break;
	case fw_format_zstd:
		stream->state.zstd = ZSTD_createDStream();
		good = stream->state.zstd != NULL &&
		       !ZSTD_isError(ZSTD_DCtx_setParameter(stream->state.zstd, ZSTD_d_windowLogMax,
							    window_log + 1));
		if (!good)
			ZSTD_freeDStream(stream->state.zstd);
		break;
	case fw_format_brotli:
		stream->state.brotli = BrotliDecoderCreateInstance(NULL, NULL, NULL);
		good = stream->state.brotli != NULL;
		break;
	}
	if (!good) {
		free(stream);
		return NULL;
	}
	return stream;
}

void fw_stream_free(fw_stream *stream)
{
	if (stream == NULL)
		return;
	switch (stream->format) {
	case fw_format_deflate:
	case fw_format_gzip:
		inflateEnd(&stream->state.zlib);
		break;
	case fw_format_xz:
		xz_dec_end(stream->state.xz);
		break;
	case fw_format_zstd:
		ZSTD_freeDStream(stream->state.zstd);
		break;
	case fw_format_brotli:
		BrotliDecoderDestroyInstance(stream->state.brotli);
		break;
	}
	free(stream);
}

static int zlib_run(fw_stream *stream, const uint8_t *input, size_t input_size, size_t *consumed,
		    uint8_t *output, size_t output_size, size_t *produced)
{
	z_stream *zlib = &stream->state.zlib;
	if (stream->ended) {
		/* Another member of the same gzip file, or padding. */
		size_t zeros = 0;
		while (zeros < input_size && input[zeros] == 0)
			++zeros;
		if (zeros > 0 || input_size == 0) {
			*consumed = zeros;
			return input_size == 0 ? 1 : 0;
		}
		if (inflateReset(zlib) != Z_OK)
			return -1;
		stream->ended = 0;
	}
	zlib->next_in = (Bytef *)(uintptr_t)input;
	zlib->avail_in = (uInt)input_size;
	zlib->next_out = output;
	zlib->avail_out = (uInt)output_size;
	const int result = inflate(zlib, Z_NO_FLUSH);
	*consumed = input_size - zlib->avail_in;
	*produced = output_size - zlib->avail_out;
	if (result == Z_STREAM_END) {
		if (stream->format == fw_format_deflate)
			return 1;
		stream->ended = 1;
		return 0;
	}
	if (result == Z_MEM_ERROR)
		return -2;
	return result == Z_OK || result == Z_BUF_ERROR ? 0 : -1;
}

int fw_stream_run(fw_stream *stream, const uint8_t *input, size_t input_size, size_t *consumed,
		  uint8_t *output, size_t output_size, size_t *produced)
{
	*consumed = 0;
	*produced = 0;
	if (input_size > INT_MAX)
		input_size = INT_MAX;
	if (output_size > INT_MAX)
		output_size = INT_MAX;
	switch (stream->format) {
	case fw_format_deflate:
	case fw_format_gzip:
		return zlib_run(stream, input, input_size, consumed, output, output_size, produced);
	case fw_format_xz: {
		struct xz_buf buffer = {.in = input,
					.in_pos = 0,
					.in_size = input_size,
					.out = output,
					.out_pos = 0,
					.out_size = output_size};
		enum xz_ret result;
		do
			result = xz_dec_run(stream->state.xz, &buffer);
		while (result == XZ_UNSUPPORTED_CHECK);
		*consumed = buffer.in_pos;
		*produced = buffer.out_pos;
		if (result == XZ_STREAM_END)
			return 1;
		if (result == XZ_MEM_ERROR || result == XZ_MEMLIMIT_ERROR)
			return -2;
		return result == XZ_OK || result == XZ_BUF_ERROR ? 0 : -1;
	}
	case fw_format_zstd: {
		ZSTD_inBuffer in = {input, input_size, 0};
		ZSTD_outBuffer out = {output, output_size, 0};
		const size_t result = ZSTD_decompressStream(stream->state.zstd, &out, &in);
		*consumed = in.pos;
		*produced = out.pos;
		if (ZSTD_isError(result))
			return ZSTD_getErrorCode(result) == ZSTD_error_frameParameter_windowTooLarge ||
					       ZSTD_getErrorCode(result) == ZSTD_error_memory_allocation
				       ? -2
				       : -1;
		return result == 0 ? 1 : 0;
	}
	case fw_format_brotli: {
		size_t in_left = input_size, out_left = output_size;
		const uint8_t *in = input;
		uint8_t *out = output;
		const BrotliDecoderResult result = BrotliDecoderDecompressStream(
			stream->state.brotli, &in_left, &in, &out_left, &out, NULL);
		*consumed = input_size - in_left;
		*produced = output_size - out_left;
		if (result == BROTLI_DECODER_RESULT_SUCCESS)
			return 1;
		return result == BROTLI_DECODER_RESULT_ERROR ? -1 : 0;
	}
	}
	return -1;
}

fw_stream *fw_stream_copy(fw_stream *stream)
{
	if (stream->format != fw_format_deflate && stream->format != fw_format_gzip)
		return NULL;
	fw_stream *copy = calloc(1, sizeof *copy);
	if (copy == NULL)
		return NULL;
	copy->format = stream->format;
	copy->ended = stream->ended;
	if (inflateCopy(&copy->state.zlib, &stream->state.zlib) != Z_OK) {
		free(copy);
		return NULL;
	}
	return copy;
}

long fw_xz_block(const uint8_t *input, size_t input_size, uint8_t *output, size_t output_size)
{
	xz_prepare();
	struct xz_dec *decoder = xz_dec_init(XZ_SINGLE, 0);
	if (decoder == NULL)
		return -1;
	struct xz_buf buffer = {.in = input, .in_size = input_size, .out = output, .out_size = output_size};
	const enum xz_ret result = xz_dec_run(decoder, &buffer);
	xz_dec_end(decoder);
	return result == XZ_STREAM_END ? (long)buffer.out_pos : -1;
}

long fw_bzip2_block(const uint8_t *input, size_t input_size, uint8_t *output, size_t output_size)
{
	if (input_size > INT_MAX || output_size > INT_MAX)
		return -1;
	unsigned int produced = (unsigned int)output_size;
	const int result = BZ2_bzBuffToBuffDecompress((char *)output, &produced,
						      (char *)(uintptr_t)input,
						      (unsigned int)input_size, 0, 0);
	return result == BZ_OK ? (long)produced : -1;
}

long fw_zstd_block(const uint8_t *input, size_t input_size, uint8_t *output, size_t output_size,
		   int partial)
{
	if (!partial) {
		const size_t result = ZSTD_decompress(output, output_size, input, input_size);
		return ZSTD_isError(result) ? -1 : (long)result;
	}
	ZSTD_DStream *decoder = ZSTD_createDStream();
	if (decoder == NULL)
		return -1;
	ZSTD_inBuffer in = {input, input_size, 0};
	ZSTD_outBuffer out = {output, output_size, 0};
	long produced = -1;
	for (;;) {
		const size_t in_before = in.pos, out_before = out.pos;
		const size_t result = ZSTD_decompressStream(decoder, &out, &in);
		if (ZSTD_isError(result))
			break;
		if (result == 0 || out.pos == out.size) {
			produced = (long)out.pos;
			break;
		}
		if (in.pos == in_before && out.pos == out_before)
			break;
	}
	ZSTD_freeDStream(decoder);
	return produced;
}

long fw_deflate_block(const uint8_t *input, size_t input_size, uint8_t *output, size_t output_size,
		      int partial)
{
	z_stream zlib;
	if (input_size > INT_MAX || output_size > INT_MAX)
		return -1;
	memset(&zlib, 0, sizeof zlib);
	if (inflateInit2(&zlib, -15) != Z_OK)
		return -1;
	zlib.next_in = (Bytef *)(uintptr_t)input;
	zlib.avail_in = (uInt)input_size;
	zlib.next_out = output;
	zlib.avail_out = (uInt)output_size;
	const int result = inflate(&zlib, partial ? Z_SYNC_FLUSH : Z_FINISH);
	const long produced = (long)(output_size - zlib.avail_out);
	inflateEnd(&zlib);
	if (result == Z_STREAM_END)
		return produced;
	return partial && result == Z_OK && produced == (long)output_size ? produced : -1;
}

long fw_microlzma_block(const uint8_t *input, size_t input_size, uint8_t *output, size_t output_size)
{
	if (input_size > INT_MAX || output_size > INT_MAX || input_size == 0)
		return -1;
	struct xz_dec_microlzma *decoder = xz_dec_microlzma_alloc(XZ_SINGLE, 1U << 23);
	if (decoder == NULL)
		return -1;
	xz_dec_microlzma_reset(decoder, (uint32_t)input_size, (uint32_t)output_size, 0);
	struct xz_buf buffer = {.in = input, .in_size = input_size, .out = output, .out_size = output_size};
	const enum xz_ret result = xz_dec_microlzma_run(decoder, &buffer);
	xz_dec_microlzma_end(decoder);
	if (result != XZ_OK && result != XZ_STREAM_END)
		return -1;
	return buffer.out_pos == output_size ? (long)output_size : -1;
}
