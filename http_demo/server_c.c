#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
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

static int shared_listen_fd;
static int worker_kqs[WORKERS];
static char batch_buf[BATCH_MAX * RESP_LEN];

static void set_nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static void *worker(void *arg) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    int wid = (int)(intptr_t)arg;
    int kq = worker_kqs[wid];
    struct kevent events[MAX_EVENTS];
    char rbuf[16384];
    int next_w = 0;

    for (;;) {
        int n = kevent(kq, NULL, 0, events, MAX_EVENTS, NULL);
        for (int i = 0; i < n; i++) {
            int fd = (int)events[i].ident;
            if (fd == shared_listen_fd) {
                for (;;) {
                    int cfd = accept(shared_listen_fd, NULL, NULL);
                    if (cfd < 0) break;
                    int one = 1;
                    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
                    set_nonblock(cfd);
                    struct kevent cev;
                    EV_SET(&cev, cfd, EVFILT_READ, EV_ADD | EV_ENABLE | EV_CLEAR, 0, 0, NULL);
                    kevent(worker_kqs[next_w], &cev, 1, NULL, 0, NULL);
                    next_w = 1 - next_w;
                }
            } else {
                intptr_t avail = events[i].data;
                for (;;) {
                    ssize_t rn = read(fd, rbuf, sizeof(rbuf));
                    if (rn > 0) {
                        if (rn <= 256 && rn >= 4) {
                            uint32_t tail;
                            memcpy(&tail, rbuf + rn - 4, 4);
                            if (tail == CRLFCRLF) {
                                write(fd, batch_buf, RESP_LEN);
                                if (rn >= avail && rn < (ssize_t)sizeof(rbuf)) break;
                                continue;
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
                            write(fd, batch_buf, (size_t)chunk * RESP_LEN);
                            reqs -= chunk;
                        }
                        if (rn >= avail && rn < (ssize_t)sizeof(rbuf)) break;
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
    for (int i = 0; i < BATCH_MAX; i++) memcpy(batch_buf + i * RESP_LEN, RESP, RESP_LEN);
    shared_listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1;
    setsockopt(shared_listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    set_nonblock(shared_listen_fd);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons(PORT);
    bind(shared_listen_fd, (struct sockaddr *)&addr, sizeof(addr));
    listen(shared_listen_fd, 1024);
    for (int i = 0; i < WORKERS; i++) worker_kqs[i] = kqueue();
    struct kevent ev;
    EV_SET(&ev, shared_listen_fd, EVFILT_READ, EV_ADD | EV_ENABLE, 0, 0, NULL);
    kevent(worker_kqs[0], &ev, 1, NULL, 0, NULL);
    pthread_t t1;
    pthread_create(&t1, NULL, worker, (void *)1);
    worker((void *)0);
    return 0;
}
