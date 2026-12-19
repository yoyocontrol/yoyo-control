#!/bin/sh
# Checks the driver's code without installing it: test/driver_test.c loads a test build of the bundle's executable
# and drives its interface directly (properties, the feed).
set -eu
cd "$(dirname "$0")"
mkdir -p build
clang -bundle -O1 -g -Wall -Wextra -fsanitize=address,undefined YoyoMic.c -o build/YoyoMic.test.bundle -framework CoreAudio -framework CoreFoundation
clang -O1 -g -Wall -fsanitize=address,undefined test/driver_test.c -o build/driver_test -framework CoreAudio -framework CoreFoundation
build/driver_test "$(pwd)/build/YoyoMic.test.bundle"
