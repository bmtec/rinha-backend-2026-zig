# syntax=docker/dockerfile:1.6
#
# Experimento local: API em Zig, com builder/LB C reutilizados do nosso código.
# O índice continua sendo gerado durante o build a partir das referências.

FROM --platform=linux/amd64 debian:bookworm AS zig-build
ARG ZIG_VERSION=0.13.0
WORKDIR /app
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl xz-utils gcc libc6-dev zlib1g-dev make \
 && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-linux-x86_64-${ZIG_VERSION}.tar.xz" -o /tmp/zig.tar.xz \
 && mkdir -p /opt/zig \
 && tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1 \
 && rm /tmp/zig.tar.xz
COPY src ./src
RUN mkdir -p /app/out \
 && gcc -O3 -march=haswell -mavx2 -mfma -flto -fno-plt -DNDEBUG -Wall -Wextra -Wno-unused-parameter \
    src/net.c src/lb.c -o /app/out/lb -flto -pthread \
 && gcc -O3 -march=haswell -mavx2 -mfma -flto -fno-plt -DNDEBUG -Wall -Wextra -Wno-unused-parameter -ffp-contract=off \
    src/distance.c src/builder.c -o /app/out/builder -flto -pthread -lz -lm \
 && /opt/zig/zig build-exe src/api.zig \
    -O ReleaseFast -target x86_64-linux-gnu -mcpu haswell -lc \
    -Isrc -femit-bin=/app/out/api \
    -cflags -O3 -march=haswell -mavx2 -mfma -DNDEBUG -std=gnu11 -- src/helper.c src/distance.c

FROM --platform=linux/amd64 zig-build AS index
ARG CENTROIDS=2048
ARG KMEANS_ITERS=15
ARG BUILDER_THREADS=0
ARG INIT_MODE=rust
COPY resources/references.json.gz /resources/references.json.gz
RUN mkdir -p /output \
 && CENTROIDS="$CENTROIDS" KMEANS_ITERS="$KMEANS_ITERS" BUILDER_THREADS="$BUILDER_THREADS" INIT_MODE="$INIT_MODE" \
    /app/out/builder /resources/references.json.gz /output/index.bin

FROM --platform=linux/amd64 debian:bookworm-slim AS api
LABEL org.opencontainers.image.licenses="MIT"
COPY --from=zig-build /app/out/api /usr/local/bin/api
COPY --from=zig-build /app/out/lb /usr/local/bin/lb
COPY --from=index /output/index.bin /data/index.bin
RUN mkdir -p /sockets
ENV INDEX_PATH=/data/index.bin \
    NPROBE=10 \
    REPAIR_PROBE=48 \
    REPAIR_MIN=1 \
    REPAIR_MAX=4
