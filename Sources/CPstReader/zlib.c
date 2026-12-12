//
//  zlib.c
//

#include "CPstReader.h"
#include <limits.h>
#include <string.h>
#include <zlib.h>

uint32_t cpstreader_crc32(uint32_t seed, const void *bytes, size_t count) {
    uLong crc = ~seed & 0xFFFFFFFFu;
    const Bytef *p = (const Bytef *)bytes;
    while (count > 0) {
        uInt chunk = count > UINT_MAX ? UINT_MAX : (uInt)count;
        crc = crc32(crc, p, chunk);
        p += chunk;
        count -= chunk;
    }
    return ~(uint32_t)crc;
}

long cpstreader_inflate(const void *source, size_t sourceCount, void *destination, size_t capacity) {
    if (sourceCount > UINT_MAX || capacity > UINT_MAX || capacity > LONG_MAX) {
        return -1;
    }

    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) {
        return -1;
    }

    stream.next_in = (Bytef *)source;
    stream.avail_in = (uInt)sourceCount;
    stream.next_out = (Bytef *)destination;
    stream.avail_out = (uInt)capacity;
    int result = inflate(&stream, Z_FINISH);
    long written = (long)(capacity - stream.avail_out);
    inflateEnd(&stream);
    // Z_STREAM_END: the whole stream fitted. Z_OK or Z_BUF_ERROR with no room left: it holds more than
    // `capacity`, of which the first `capacity` bytes were written.
    if (result == Z_STREAM_END || ((result == Z_OK || result == Z_BUF_ERROR) && stream.avail_out == 0)) {
        return written;
    }
    return -1;
}
