#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static const char REQ[] =
    "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n";

typedef struct {
    int port;
    int conns;
    int pipeline;
    double duration_s;
    uint64_t done_reqs;
    uint64_t errors;
} WorkerArg;

static double now_s(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static int connect_one(int port) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    return fd;
}

static void *worker(void *arg) {
    WorkerArg *wa = (WorkerArg *)arg;
    int epfd = epoll_create1(EPOLL_CLOEXEC);
    size_t req_len = sizeof(REQ) - 1;
    int pipe_n = wa->pipeline > 0 ? wa->pipeline : 1;
    char *pbuf = (char *)malloc(req_len * (size_t)pipe_n);
    for (int i = 0; i < pipe_n; i++) {
        memcpy(pbuf + (size_t)i * req_len, REQ, req_len);
    }
    size_t pbuf_len = req_len * (size_t)pipe_n;
    int *fds = (int *)malloc(sizeof(int) * (size_t)wa->conns);
    for (int i = 0; i < wa->conns; i++) {
        fds[i] = connect_one(wa->port);
        if (fds[i] < 0) {
            wa->errors++;
            continue;
        }
        struct epoll_event ev;
        ev.events = EPOLLIN | EPOLLET;
        ev.data.fd = fds[i];
        epoll_ctl(epfd, EPOLL_CTL_ADD, fds[i], &ev);
        send(fds[i], pbuf, pbuf_len, MSG_NOSIGNAL);
    }

    struct epoll_event events[256];
    char rbuf[16384];
    int *inflight = (int *)calloc((size_t)wa->conns + 1024, sizeof(int));
    double deadline = now_s() + wa->duration_s;
    while (now_s() < deadline) {
        int n = epoll_wait(epfd, events, 256, 50);
        for (int i = 0; i < n; i++) {
            int fd = events[i].data.fd;
            for (;;) {
                ssize_t rn = recv(fd, rbuf, sizeof(rbuf), 0);
                if (rn > 0) {
                    int got = 0;
                    if (pipe_n == 1 && rn <= 256 && rn >= 13 &&
                        memcmp(rbuf + rn - 13, "Hello, World!", 13) == 0) {
                        got = 1;
                    } else {
                        for (ssize_t j = 0; j + 12 < rn; j++) {
                            if (memcmp(rbuf + j, "Hello, World!", 13) == 0) {
                                got++;
                                j += 12;
                            }
                        }
                    }
                    if (got > 0) {
                        wa->done_reqs += (uint64_t)got;
                        if (pipe_n == 1) {
                            send(fd, pbuf, req_len, MSG_NOSIGNAL);
                        } else {
                            inflight[fd] += got;
                            if (inflight[fd] >= pipe_n) {
                                int send_n = inflight[fd] > 32 ? 32 : inflight[fd];
                                send(fd, pbuf, req_len * (size_t)send_n, MSG_NOSIGNAL);
                                inflight[fd] -= send_n;
                            }
                        }
                    }
                    if (rn < (ssize_t)sizeof(rbuf)) break;
                } else if (rn == 0) {
                    close(fd);
                    wa->errors++;
                    break;
                } else {
                    break;
                }
            }
        }
    }
    free(inflight);
    free(pbuf);
    for (int i = 0; i < wa->conns; i++) {
        if (fds[i] >= 0) close(fds[i]);
    }
    free(fds);
    close(epfd);
    return NULL;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    if (argc < 5) {
        fprintf(stderr, "usage: %s <port> <threads> <conns> <seconds> [pipeline]\n", argv[0]);
        return 2;
    }
    int port = atoi(argv[1]);
    int threads = atoi(argv[2]);
    int conns = atoi(argv[3]);
    double secs = atof(argv[4]);
    int pipeline = argc >= 6 ? atoi(argv[5]) : 1;

    WorkerArg *args = (WorkerArg *)calloc((size_t)threads, sizeof(WorkerArg));
    pthread_t *pt = (pthread_t *)calloc((size_t)threads, sizeof(pthread_t));
    int base = conns / threads;
    int rem = conns % threads;
    double t0 = now_s();
    for (int i = 0; i < threads; i++) {
        args[i].port = port;
        args[i].conns = base + (i < rem ? 1 : 0);
        args[i].pipeline = pipeline;
        args[i].duration_s = secs;
        pthread_create(&pt[i], NULL, worker, &args[i]);
    }
    uint64_t total = 0, errs = 0;
    for (int i = 0; i < threads; i++) {
        pthread_join(pt[i], NULL);
        total += args[i].done_reqs;
        errs += args[i].errors;
    }
    double dt = now_s() - t0;
    printf("port=%d t=%d c=%d pipe=%d reqs=%llu err=%llu rps=%.2f\n",
           port, threads, conns, pipeline,
           (unsigned long long)total, (unsigned long long)errs,
           (double)total / dt);
    free(args);
    free(pt);
    return 0;
}
