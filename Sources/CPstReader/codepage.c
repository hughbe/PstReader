//
//  codepage.c
//
//  Converts text in a Windows code page to UTF-8 with the C library's iconv. Foundation on Apple platforms converts
//  every Windows code page, but swift-corelibs-foundation on Linux converts few of them, so PstReader uses this there.
//

#include "CPstReader.h"

#if defined(__linux__) || defined(CPSTREADER_ICONV)
#include <errno.h>
#include <iconv.h>

long cpstreader_iconv_to_utf8(const char *encoding, const void *source, size_t count, void *destination, size_t capacity) {
    iconv_t converter = iconv_open("UTF-8", encoding);
    if (converter == (iconv_t)-1) {
        return -2;
    }

    char *input = (char *)source;
    size_t inputLeft = count;
    char *output = (char *)destination;
    size_t outputLeft = capacity;
    size_t result = iconv(converter, &input, &inputLeft, &output, &outputLeft);
    if (result != (size_t)-1) {
        // Ends any shift sequence, as stateful encodings such as ISO-2022-JP need.
        result = iconv(converter, NULL, NULL, &output, &outputLeft);
    }
    int error = errno;
    iconv_close(converter);
    if (result == (size_t)-1) {
        return error == E2BIG ? -3 : -1;
    }
    return (long)(capacity - outputLeft);
}
#endif
