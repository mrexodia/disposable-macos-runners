# Linux test rigs for vmgate and runner-slot. From the repository root:
#   docker build -t studio-ci-tests -f tests/Dockerfile .
#   docker run --rm --privileged studio-ci-tests
# --privileged: the gateway test needs a network namespace and a TAP device.
FROM golang:1.26 AS go

FROM ubuntu:24.04
COPY --from=go /usr/local/go /usr/local/go
ENV PATH=/usr/local/go/bin:/usr/sbin:/usr/bin:/sbin:/bin
RUN apt-get update && apt-get install -y --no-install-recommends \
      bind9-dnsutils ca-certificates curl ethtool gcc iproute2 iputils-ping libc6-dev make netcat-openbsd \
      openssl procps python3 udhcpc \
    && rm -rf /var/lib/apt/lists/*
# microsocks with support for half-closed connections, which the official version drops
RUN mkdir /microsocks \
    && curl -fsSL https://github.com/mrexodia/microsocks/archive/460d1c4ded515e05ef5926a5b9e5feb58249534c.tar.gz \
       | tar xz -C /microsocks --strip-components=1 \
    && make -C /microsocks && cp /microsocks/microsocks /usr/bin/
WORKDIR /src
COPY . .
RUN cd vmgate && go vet ./... && go build -o ../build/vmgate .
RUN cd tests/gateway && go build -o dnsd-bin ./dnsd \
    && mkdir -p www && echo "hello through the proxy" > www/hello.txt \
    && head -c 209715200 /dev/urandom > www/big.bin
CMD ["bash", "-c", "tests/slot/run-slot-tests.sh; a=$?; tests/gateway/run-tests.sh microsocks; b=$?; exit $((a | b))"]
