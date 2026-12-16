#!/bin/sh
# Builds the fuzzer with libFuzzer and AddressSanitizer, and runs it on PstReader's sample files. Options are
# passed to libFuzzer, for example -max_total_time=600, or -jobs=8 -workers=8 to run eight fuzzers at once.
# See README.md.
set -eu
cd "$(dirname "$0")"

swift build -c release --build-path .build-fuzz --product PstReaderFuzz \
    -Xswiftc -sanitize=fuzzer,address -Xswiftc -parse-as-library -Xswiftc -DFUZZING \
    -Xcc -fsanitize=fuzzer-no-link,address

# The seeds are the sample files under 1 MB. The inputs libFuzzer finds are kept in memory rather than written to a
# corpus folder, because each is a whole PST file and they would fill gigabytes within an hour. Crashes, hangs and
# leaks are written to artifacts.
find "$PWD/../Tests/PstReaderTests/Resources" -name '*.pst' -size -1024k | tr '\n' ',' > .build-fuzz/seeds
mkdir -p artifacts

status=0
.build-fuzz/release/PstReaderFuzz -seed_inputs=@.build-fuzz/seeds -artifact_prefix=artifacts/ -timeout=30 \
    -rss_limit_mb=4096 "$@" || status=$?
if [ -n "$(ls artifacts)" ]; then
    echo "The fuzzer found inputs that fail:"
    ls -l artifacts
    exit 1
fi
exit $status
