#!/bin/bash
# Exercise the embedded client with the pinned FRPS on loopback only.
# Each run disables the other listener so an accidental fallback fails.
set -eu
cd "$(dirname "$0")"
work=$(mktemp -d)
pid=
cleanup() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT
go build -tags noweb -o "$work/frps" github.com/fatedier/frp/cmd/frps
export TEST_BASE=36000 TEST_EAGLER_HOST=test.example.org TEST_HTTP_PORT=18080
export TEST_CERT="$work/cert.pem"
TEST_TICKET=$(openssl rand -hex 32)
export TEST_TICKET
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
    -addext subjectAltName=IP:127.0.0.1 -keyout "$work/key.pem" -out "$TEST_CERT" \
    2>"$work/openssl.log" || { cat "$work/openssl.log"; exit 1; }

for protocol in quic tcp; do
    echo "Testing $protocol"
    if [ "$protocol" = quic ]; then
        tcp=17000
        udp=30000
    else
        tcp=7000
        udp=0
    fi
    cat >"$work/frps.toml" <<CONFIG
bindAddr = "127.0.0.1"
bindPort = $tcp
quicBindPort = $udp
vhostHTTPPort = $TEST_HTTP_PORT
transport.tls.force = true
transport.tls.certFile = "$TEST_CERT"
transport.tls.keyFile = "$work/key.pem"
CONFIG
    "$work/frps" -c "$work/frps.toml" >"$work/frps.log" 2>&1 &
    pid=$!
    sleep 0.5
    if ! kill -0 "$pid" || ! env -u http_proxy go test -count=1 .; then
        cat "$work/frps.log"
        exit 1
    fi
    kill "$pid"
    wait "$pid" 2>/dev/null || true
    pid=
done
