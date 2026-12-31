/* The app's side of idream-setup.sh, for its tests: host/share.c itself, reachable on a TCP port as it is for the guest
   at 10.0.2.4 port 80. share_host ADDRESS PORT FOLDER AGENT.GZ takes commands on standard input:
     zone NAME, updates keep|off, allow 0|1, location LAT LON ACC, clip TEXT, status, seen, quit
   and answers "ok", or what was asked for with a line "." after it. */
#include "share.h"

#include <arpa/inet.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static char sock[100];

/* One connection of the guest's, both ways, until either side is done. */
static void *carry(void *arg) {
    int guest = (int)(intptr_t)arg, app = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un to = {.sun_family = AF_UNIX};
    strcpy(to.sun_path, sock);
    if (connect(app, (struct sockaddr *)&to, sizeof to) == 0) {
        struct pollfd p[2] = {{guest, POLLIN, 0}, {app, POLLIN, 0}};
        char buf[65536];
        for (int open = 1; open && poll(p, 2, -1) > 0;) {
            for (int i = 0; i < 2 && open; i++) {
                if (!(p[i].revents & (POLLIN | POLLHUP | POLLERR))) continue;
                ssize_t got = read(p[i].fd, buf, sizeof buf);
                if (got <= 0) open = 0;
                for (ssize_t at = 0, w; at < got && open; at += w)
                    if ((w = write(p[!i].fd, buf + at, (size_t)(got - at))) <= 0) { open = 0; break; }
            }
        }
    }
    close(app);
    close(guest);
    return NULL;
}

static void *serve(void *arg) {
    int server = (int)(intptr_t)arg;
    for (int fd; (fd = accept(server, NULL, NULL)) >= 0;) {
        pthread_t t;
        pthread_create(&t, NULL, carry, (void *)(intptr_t)fd);
        pthread_detach(t);
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc != 5) return 2;
    signal(SIGPIPE, SIG_IGN);
    snprintf(sock, sizeof sock, "/tmp/share_host.%d", (int)getpid());
    if (hv_share_start(argv[3], sock, argv[4]) != 0) return 1;
    int server = socket(AF_INET, SOCK_STREAM, 0), on = 1;
    setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    struct sockaddr_in at = {.sin_family = AF_INET, .sin_port = htons((uint16_t)atoi(argv[2]))};
    inet_pton(AF_INET, argv[1], &at.sin_addr);
    if (bind(server, (struct sockaddr *)&at, sizeof at) != 0 || listen(server, 16) != 0) {
        perror("share_host");
        return 1;
    }
    pthread_t t;
    pthread_create(&t, NULL, serve, (void *)(intptr_t)server);
    puts("ok");
    fflush(stdout);
    char line[512], text[400];
    double lat, lon, acc;
    int n;
    while (fgets(line, sizeof line, stdin) && strcmp(line, "quit\n") != 0) {
        if (sscanf(line, "zone %399s", text) == 1) hv_share_set_timezone(text);
        else if (sscanf(line, "updates %399s", text) == 1) hv_share_set_keep_updates(!strcmp(text, "keep"));
        else if (sscanf(line, "allow %d", &n) == 1) hv_share_set_location_allowed(n);
        else if (sscanf(line, "location %lf %lf %lf", &lat, &lon, &acc) == 3) hv_share_set_location(lat, lon, 12, acc, 0);
        else if (sscanf(line, "clip %399s", text) == 1) hv_share_set_clipboard(text);
        else if (!strcmp(line, "status\n")) {
            char *s = hv_share_setup_status();
            printf("%s.\n", s ? s : "");
            free(s);
            fflush(stdout);
            continue;
        } else if (!strcmp(line, "seen\n")) {
            printf("%ld %ld\n.\n", hv_share_setup_seen(), hv_share_agent_seen());
            fflush(stdout);
            continue;
        }
        puts("ok");
        fflush(stdout);
    }
    unlink(sock);
    return 0;
}
