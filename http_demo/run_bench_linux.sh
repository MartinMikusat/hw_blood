#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

run_one() {
    local name="$1"
    local bin="$2"
    local port="$3"

    echo "================================================================"
    echo "SERVER: $name ($bin) on port $port"
    echo "================================================================"

    "$bin" >/tmp/bench_srv.log 2>&1 &
    local pid=$!
    sleep 0.5
    if ! kill -0 "$pid" 2>/dev/null; then
        echo "Server $name failed to start!"
        cat /tmp/bench_srv.log
        return 1
    fi

    # Verify HTTP response
    local resp
    resp=$(curl -sS -w '\n%{http_code}' "http://127.0.0.1:${port}/")
    echo "Smoke check: $(echo "$resp" | tr '\n' ' ')"

    for c in 64 100 200; do
        echo "--- wrk -t2 -c${c} -d10s (non-pipelined) ---"
        pidstat -p "$pid" 2 4 >/tmp/bench_cpu.log 2>&1 &
        local ps_pid=$!
        wrk -t2 -c"${c}" -d10s --latency "http://127.0.0.1:${port}/"
        wait "$ps_pid" 2>/dev/null || true
        grep "Average:" /tmp/bench_cpu.log | tail -n 1 || true
    done

    echo "--- bench_client_linux pipe=16 (t=2 c=64 d=5s) ---"
    pidstat -p "$pid" 1 4 >/tmp/bench_cpu.log 2>&1 &
    local ps_pid=$!
    ./http_demo/bench_client_linux "$port" 2 64 5 16
    wait "$ps_pid" 2>/dev/null || true
    grep "Average:" /tmp/bench_cpu.log | tail -n 1 || true

    echo "--- wrk pipeline.lua pipe=16 (t=2 c=64 d=5s) ---"
    wrk -t2 -c64 -d5s -s ./http_demo/pipeline.lua "http://127.0.0.1:${port}/" -- 16

    local vmhwm
    vmhwm=$(grep -E '^VmHWM:' "/proc/${pid}/status" || echo "VmHWM: n/a")
    echo "Peak RSS: $vmhwm"

    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    sleep 0.3
}

case "${1:-all}" in
    odin) run_one "Odin (epoll)" ./http_demo/server_odin_linux 18081 ;;
    c)    run_one "C (epoll)" ./http_demo/server_c_linux 18083 ;;
    go)   run_one "Go (net/http, GOMAXPROCS=2)" ./http_demo/server_go 18082 ;;
    all)
        run_one "Odin (epoll)" ./http_demo/server_odin_linux 18081
        run_one "C (epoll)" ./http_demo/server_c_linux 18083
        run_one "Go (net/http, GOMAXPROCS=2)" ./http_demo/server_go 18082
        ;;
    *)
        echo "usage: $0 [all|odin|c|go]"
        exit 1
        ;;
esac
