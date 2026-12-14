//
//  CPstReader.h
//
//  The system zlib's CRC-32 and inflate, which PstReader calls for every block it reads. Apple's zlib computes
//  CRC-32 with the CPU's carry-less multiply, about 16 times as fast as eight table lookups at a time. Also the
//  cipher's byte substitution, and, on Linux, code page conversion with iconv.
//

#ifndef CPSTREADER_H
#define CPSTREADER_H

#include <stddef.h>
#include <stdint.h>

/// [MS-PST] 5.3: the reflected CRC-32 of `count` bytes, polynomial 0xEDB88320, starting from `seed` with no
/// inversion before or after. zlib's crc32 inverts both, which is undone here.
uint32_t cpstreader_crc32(uint32_t seed, const void *bytes, size_t count);

/// Inflates a raw deflate stream (RFC 1951, with no zlib header) into `destination`. Returns the number of bytes
/// written, which is `capacity` if the stream holds more than that, or -1 if the stream isn't valid deflate data.
long cpstreader_inflate(const void *source, size_t sourceCount, void *destination, size_t capacity);

/// [MS-PST] 5.1: replaces each of `count` bytes from `source` with its entry in the 256-byte `table`, writing them
/// to `destination`, which may be `source`. On ARM it looks up 16 bytes at a time with NEON's table instructions.
void cpstreader_substitute(const uint8_t *table, const uint8_t *source, uint8_t *destination, size_t count);

/// Linux only: converts `count` bytes of text in `encoding`, an iconv encoding name such as "CP1251", to UTF-8 in
/// `destination`. Returns the number of bytes written; -1 if the text isn't valid in that encoding, -2 if iconv doesn't
/// know the encoding, or -3 if `capacity` is too small.
long cpstreader_iconv_to_utf8(const char *encoding, const void *source, size_t count, void *destination, size_t capacity);

#endif
