#define _GNU_SOURCE
#include <arpa/inet.h>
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
#include <unistd.h>

#define PORT 18083
#define MAX_EVENTS 256
#define WORKERS 2
#define BATCH_MAX 32
static const char RESP[] =
    "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 13\r\nConnection: keep-alive\r\n\r\nHello, World!";
#define RESP_LEN (sizeof(RESP) - 1)
#define CRLFCRLF 0x0a0d0a0du

static char batch_buf[BATCH_MAX * RESP_LEN];

static int make_listener(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        perror("socket");
        exit(1);
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = INADDR_ANY;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        perror("bind");
        exit(1);
    }
    if (listen(fd, 4096) != 0) {
        perror("listen");
        exit(1);
    }
    return fd;
}

static void *worker(void *arg) {
    (void)arg;
    int listen_fd = make_listener(PORT);
    int epfd = epoll_create1(EPOLL_CLOEXEC);
    if (epfd < 0) {
        perror("epoll_create1");
        exit(1);
    }
    struct epoll_event lev;
    lev.events = EPOLLIN | EPOLLET;
    lev.data.fd = listen_fd;
    if (epoll_ctl(epfd, EPOLL_CTL_ADD, listen_fd, &lev) < 0) {
        perror("epoll_ctl listen");
        exit(1);
    }

    struct epoll_event events[MAX_EVENTS];
    char rbuf[16384];
    int one = 1;

    for (;;) {
        int n = epoll_wait(epfd, events, MAX_EVENTS, -1);
        if (n < 0) continue;
        for (int i = 0; i < n; i++) {
            int fd = events[i].data.fd;
            if (fd == listen_fd) {
                for (;;) {
                    int cfd = accept4(listen_fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
                    if (cfd < 0) break;
                    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
                    struct epoll_event cev;
                    cev.events = EPOLLIN | EPOLLET | EPOLLRDHUP;
                    cev.data.fd = cfd;
                    epoll_ctl(epfd, EPOLL_CTL_ADD, cfd, &cev);
                }
            } else {
                if (events[i].events & (EPOLLERR | EPOLLHUP)) {
                    close(fd);
                    continue;
                }
                for (;;) {
                    ssize_t rn = recv(fd, rbuf, sizeof(rbuf), 0);
                    if (rn > 0) {
                        if (rn <= 256 && rn >= 4) {
                            uint32_t tail;
                            memcpy(&tail, rbuf + rn - 4, 4);
                            if (tail == CRLFCRLF) {
                                send(fd, batch_buf, RESP_LEN, MSG_NOSIGNAL);
                                break;
                            }
                        }
                        int reqs = 0;
                        for (ssize_t j = 0; j + 3 < rn; j++) {
                            uint32_t w;
                            memcpy(&w, rbuf + j, 4);
                            if (w == CRLFCRLF) { reqs++; j += 3; }
                        }
                        if (reqs == 0) reqs = 1;
                        while (reqs > 0) {
                            int chunk = reqs > BATCH_MAX ? BATCH_MAX : reqs;
                            send(fd, batch_buf, (size_t)chunk * RESP_LEN, MSG_NOSIGNAL);
                            reqs -= chunk;
                        }
                        if (rn < (ssize_t)sizeof(rbuf)) break;
                    } else if (rn == 0) {
                        close(fd);
                        break;
                    } else {
                        break;
                    }
                }
            }
        }
    }
    return NULL;
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    for (int i = 0; i < BATCH_MAX; i++) memcpy(batch_buf + i * RESP_LEN, RESP, RESP_LEN);
    printf("c 2-worker epoll server (SO_REUSEPORT, EPOLLET, no EAGAIN, tail-u32) listening on :%d\n", PORT);
    fflush(stdout);
    pthread_t t1;
    pthread_create(&t1, NULL, worker, (void *)1);
    worker((void *)0);
    return 0;
}
