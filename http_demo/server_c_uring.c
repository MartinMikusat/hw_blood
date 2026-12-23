#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <liburing.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define PORT 18084
#define WORKERS 2
#define BATCH_MAX 32
#define RING_ENTRIES 1024
#define BUF_SIZE 4096
#define MAX_CONNS 1024

static const char RESP[] =
    "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 13\r\nConnection: keep-alive\r\n\r\nHello, World!";
#define RESP_LEN (sizeof(RESP) - 1)
#define CRLFCRLF 0x0a0d0a0du

static char batch_buf[BATCH_MAX * RESP_LEN];

enum {
    OP_ACCEPT = 1,
    OP_RECV   = 2,
    OP_SEND   = 3,
};

typedef struct {
    int fd;
    int op;
    char buf[BUF_SIZE];
} Conn;

static int make_listener(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) { perror("socket"); exit(1); }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = INADDR_ANY;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) { perror("bind"); exit(1); }
    if (listen(fd, 4096) != 0) { perror("listen"); exit(1); }
    return fd;
}

static inline void submit_accept(struct io_uring *ring, int listen_fd) {
    struct io_uring_sqe *sqe = io_uring_get_sqe(ring);
    io_uring_prep_accept(sqe, listen_fd, NULL, NULL, SOCK_CLOEXEC);
    io_uring_sqe_set_data64(sqe, OP_ACCEPT);
}

static inline void submit_recv(struct io_uring *ring, Conn *c) {
    struct io_uring_sqe *sqe = io_uring_get_sqe(ring);
    c->op = OP_RECV;
    io_uring_prep_recv(sqe, c->fd, c->buf, BUF_SIZE, 0);
    io_uring_sqe_set_data(sqe, c);
}

static inline void submit_send(struct io_uring *ring, Conn *c, size_t len) {
    struct io_uring_sqe *sqe = io_uring_get_sqe(ring);
    c->op = OP_SEND;
    io_uring_prep_send(sqe, c->fd, batch_buf, len, MSG_NOSIGNAL);
    io_uring_sqe_set_data(sqe, c);
}

static void *worker(void *arg) {
    (void)arg;
    int listen_fd = make_listener(PORT);
    struct io_uring ring;
    struct io_uring_params params;
    memset(&params, 0, sizeof(params));
    params.flags = IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN;
    int ret = io_uring_queue_init_params(RING_ENTRIES, &ring, &params);
    if (ret < 0) {
        memset(&params, 0, sizeof(params));
        ret = io_uring_queue_init_params(RING_ENTRIES, &ring, &params);
        if (ret < 0) {
            fprintf(stderr, "io_uring_queue_init failed: %d\n", ret);
            exit(1);
        }
    }

    submit_accept(&ring, listen_fd);
    int one = 1;
    struct io_uring_cqe *cqes[256];

    for (;;) {
        io_uring_submit_and_wait(&ring, 1);
        unsigned head;
        unsigned count = io_uring_peek_batch_cqe(&ring, cqes, 256);
        (void)head;
        for (unsigned i = 0; i < count; i++) {
            struct io_uring_cqe *cqe = cqes[i];
            uint64_t ud = io_uring_cqe_get_data64(cqe);
            int res = cqe->res;
            if (ud == OP_ACCEPT) {
                submit_accept(&ring, listen_fd);
                if (res >= 0) {
                    setsockopt(res, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
                    Conn *c = (Conn *)malloc(sizeof(Conn));
                    c->fd = res;
                    submit_recv(&ring, c);
                }
            } else {
                Conn *c = (Conn *)(uintptr_t)ud;
                if (res <= 0) {
                    close(c->fd);
                    free(c);
                } else if (c->op == OP_RECV) {
                    size_t slen = RESP_LEN;
                    if (res > 256) {
                        int reqs = 0;
                        for (int j = 0; j + 3 < res; j++) {
                            uint32_t w;
                            memcpy(&w, c->buf + j, 4);
                            if (w == CRLFCRLF) { reqs++; j += 3; }
                        }
                        if (reqs == 0) reqs = 1;
                        if (reqs > BATCH_MAX) reqs = BATCH_MAX;
                        slen = (size_t)reqs * RESP_LEN;
                    }
                    submit_send(&ring, c, slen);
                } else {
                    submit_recv(&ring, c);
                }
            }
        }
        io_uring_cq_advance(&ring, count);
    }
    return NULL;
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    for (int i = 0; i < BATCH_MAX; i++) memcpy(batch_buf + i * RESP_LEN, RESP, RESP_LEN);
    printf("c 2-worker io_uring server (SO_REUSEPORT, SINGLE_ISSUER, DEFER_TASKRUN) listening on :%d\n", PORT);
    fflush(stdout);
    pthread_t t1;
    pthread_create(&t1, NULL, worker, (void *)1);
    worker((void *)0);
    return 0;
}
