#!/bin/bash
# Build the basic PEAQ utility in an isolated image using a pinned source checkout.
set -eu
src=$1
test "$(git -C "$src" rev-parse HEAD)" = 7397e49f5ede2f2429fb78f6663784e548401fec
git -C "$src" diff --quiet HEAD -- src
docker build --tag stock-peaq:7397e49 -f - "$src/src" <<'EOF'
FROM ubuntu:24.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends gcc libc6-dev pkg-config libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev gstreamer1.0-plugins-base gstreamer1.0-plugins-good && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY . .
RUN printf '#define PACKAGE "gstpeaq"\n#define PACKAGE_VERSION "7397e49"\n#define PACKAGE_NAME PACKAGE\n#define PACKAGE_URL "https://github.com/HSU-ANT/gstpeaq"\n#define PACKAGE_BUGREPORT ""\n#define PACKAGE_STRING PACKAGE\n' > config.h && \
 gcc -I. -O2 -shared -fPIC -include config.h -o libgstpeaq.so gstpeaq.c gstpeaqplugin.c earmodel.c leveladapter.c modpatt.c fftearmodel.c fbearmodel.c movaccum.c movs.c nn.c $(pkg-config --cflags --libs gstreamer-1.0 gstreamer-base-1.0 gstreamer-fft-1.0) -lm && \
 gcc -I. -O2 -include config.h -o /usr/local/bin/peaq peaq.c $(pkg-config --cflags --libs gstreamer-1.0)
ENV GST_PLUGIN_PATH=/src
ENTRYPOINT ["peaq"]
EOF
