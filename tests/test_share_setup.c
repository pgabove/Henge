/* What host/share.c has for the setup inside macOS (tools/idream-setup.sh): the script and the settings, the long wait
   for news, the report, and the two files for a new Mac. Speaks HTTP to the real server on its Unix socket.
   With "daemon" or "flag" as its argument it only prints that file, for a plist checker. */
#include "share.h"

#include <assert.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

static char dir[64], sock[96];
static int failures, checks;
#define CHECK(x) do { checks++; if (!(x)) { failures++; fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); } } while (0)

static double now(void) {
    struct timeval t;
    gettimeofday(&t, NULL);
    return (double)t.tv_sec + t.tv_usec / 1e6;
}

/* The status, the whole answer in `all`, its body in `body`. */
static char all[1 << 20], *body;
static int ask(const char *method, const char *path, const char *data, size_t len) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un to = {.sun_family = AF_UNIX};
    strcpy(to.sun_path, sock);
    assert(connect(fd, (struct sockaddr *)&to, sizeof to) == 0);
    char head[512];
    int n = snprintf(head, sizeof head, "%s %s HTTP/1.1\r\nHost: 10.0.2.4\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n", method, path, len);
    assert(write(fd, head, (size_t)n) == n);
    for (size_t at = 0; at < len;) {
        ssize_t w = write(fd, data + at, len - at);
        assert(w > 0);
        at += (size_t)w;
    }
    size_t have = 0;
    for (ssize_t got; (got = read(fd, all + have, sizeof all - 1 - have)) > 0;) have += (size_t)got;
    close(fd);
    all[have] = 0;
    body = strstr(all, "\r\n\r\n");
    assert(body);
    body += 4;
    int status = 0;
    sscanf(all, "HTTP/1.1 %d", &status);
    return status;
}
static int get(const char *path) { return ask("GET", path, "", 0); }

static unsigned long setting_seq(void) {
    CHECK(get("/.idream/settings") == 200);
    unsigned long seq = 0;
    CHECK(sscanf(body, "seq=%lu\n", &seq) == 1);
    return seq;
}
static int has_line(const char *line) {
    size_t n = strlen(line);
    for (char *p = body; (p = strstr(p, line)); p += n)
        if ((p == body || p[-1] == '\n') && p[n] == '\n') return 1;
    return 0;
}

static void put_file(const char *name, const char *text) {
    char path[160];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE *f = fopen(path, "w");
    assert(f && fputs(text, f) >= 0);
    fclose(f);
}

static void *later_zone(void *arg) { usleep(300000); hv_share_set_timezone(arg); return NULL; }
static void *later_far(void *arg) { (void)arg; usleep(200000); hv_share_set_location(37.8223, -122.4783, 5, 10, 1); usleep(200000); hv_share_set_location(37.8276, -122.4783, 5, 10, 2); return NULL; }

int main(int argc, char **argv) {
    if (argc > 1) {
        fputs(!strcmp(argv[1], "daemon") ? hv_share_setup_daemon_plist() : hv_share_touch_flag_plist(), stdout);
        return 0;
    }
    signal(SIGPIPE, SIG_IGN);
    strcpy(dir, "/tmp/share_setup.XXXXXX");
    assert(mkdtemp(dir));
    snprintf(sock, sizeof sock, "%s/s", dir);
    char agent[96], path[256];
    snprintf(agent, sizeof agent, "%s/henge-agent.gz", dir);
    assert(hv_share_start(dir, sock, agent) == 0);

    /* The script, only when the app has it. */
    CHECK(get("/.idream/setup") == 404);
    unsigned long seq = setting_seq();
    CHECK(seq > 1000000000);
    CHECK(!strstr(body, "setup=") && !strstr(body, "agent=") && !strstr(body, "timezone="));
    CHECK(has_line("updates=off") && has_line("location=on"));
    put_file("idream-setup.sh", "#!/bin/sh\necho setup\n");
    put_file("native-touch.sh", "123456789");
    put_file("henge-agent.gz", "");
    CHECK(get("/.idream/setup") == 200 && !strcmp(body, "#!/bin/sh\necho setup\n"));
    CHECK(get("/.idream/native-touch") == 200 && !strcmp(body, "123456789"));
    CHECK(get("/.idream/setup-daemon") == 200 && !strcmp(body, hv_share_setup_daemon_plist()));

    /* The sums are cksum's. 930766865 is what POSIX's own algorithm has for "123456789". */
    CHECK(setting_seq() == seq);
    CHECK(has_line("native-touch=930766865-9") && has_line("agent=4294967295-0"));

    /* The settings. */
    static const char *const bad[] = {"", "/etc/passwd", "../../etc", "Europe/Paris; reboot", "Europe/Paris\nupdates=keep",
                                      "A234567890123456789012345678901234567890123456789012345678901234", "$HOME", "Z\xc3\xbcrich"};
    hv_share_set_timezone(NULL);
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) hv_share_set_timezone(bad[i]);
    CHECK(setting_seq() == seq && !strstr(body, "timezone="));
    hv_share_set_timezone("America/New_York");
    hv_share_set_timezone("America/New_York");
    CHECK(setting_seq() == seq + 1 && has_line("timezone=America/New_York"));
    hv_share_set_timezone("Etc/GMT+5");
    hv_share_set_keep_updates(1);
    hv_share_set_location_allowed(0);
    CHECK(setting_seq() == seq + 4 && has_line("timezone=Etc/GMT+5") && has_line("updates=keep") && has_line("location=off"));

    /* The wait: a setting ends it at once, whichever it is, and nothing does when there is no news. */
    double t = now();
    CHECK(get("/.idream/location?wait=60&settings=1") == 200 && strstr(body, "{\"settings\":"));
    CHECK(now() - t < 1);
    seq = setting_seq();
    pthread_t later;
    pthread_create(&later, NULL, later_zone, "Asia/Tokyo");
    snprintf(path, sizeof path, "/.idream/location?wait=60&settings=%lu&from=37.0,-122.0", seq);
    t = now();
    CHECK(get(path) == 200);
    char want[64];
    snprintf(want, sizeof want, "{\"settings\":%lu}", seq + 1);
    CHECK(!strcmp(body, want) && now() - t > 0.2 && now() - t < 5);
    pthread_join(later, NULL);

    /* A position isn't told when the device says that the Mac must not know. */
    hv_share_set_location(37.8199, -122.4783, 5, 12, 1767000000);
    snprintf(path, sizeof path, "/.idream/location?wait=1&settings=%lu", seq + 1);
    t = now();
    CHECK(get(path) == 204 && now() - t > 0.8 && now() - t < 5);
    CHECK(get("/.idream/location?since=0&wait=0") == 204);
    hv_share_set_location_allowed(1);
    seq = setting_seq();

    /* The first one at once, then only one that is far from there. */
    snprintf(path, sizeof path, "/.idream/location?wait=60&settings=%lu", seq);
    CHECK(get(path) == 200 && strstr(body, "\"latitude\":37.81990000,\"longitude\":-122.47830000,") && strstr(body, "\"horizontalAccuracy\":12.00"));
    snprintf(path, sizeof path, "/.idream/location?wait=1&settings=%lu&from=37.8199,-122.4783", seq);
    CHECK(get(path) == 204);
    snprintf(path, sizeof path, "/.idream/location?wait=60&settings=%lu&from=37.8199,-122.4783", seq);
    pthread_create(&later, NULL, later_far, NULL); /* 270 m off, then 860 m off */
    t = now();
    CHECK(get(path) == 200 && strstr(body, "\"latitude\":37.82760000") && now() - t > 0.3 && now() - t < 5);
    pthread_join(later, NULL);
    hv_share_set_location(0, 179.9999, 0, 5, 3); /* across the date line is near, and the poles don't break it */
    snprintf(path, sizeof path, "/.idream/location?wait=0&settings=%lu&from=0,-179.9999", seq);
    CHECK(get(path) == 204);
    snprintf(path, sizeof path, "/.idream/location?wait=0&settings=%lu&from=90,0", seq);
    CHECK(get(path) == 200);
    snprintf(path, sizeof path, "/.idream/location?wait=0&settings=%lu&from=nonsense", seq);
    CHECK(get(path) == 200);

    /* As the agent asks, since it last asked, and one that counted with an earlier run of the app. */
    CHECK(get("/.idream/location?since=0") == 200);
    unsigned long loc = 0;
    CHECK(strstr(all, "X-Henge-Seq: ") && sscanf(strstr(all, "X-Henge-Seq: "), "X-Henge-Seq: %lu", &loc) == 1 && loc >= 4);
    snprintf(path, sizeof path, "/.henge/location?since=%lu&wait=0", loc);
    CHECK(get(path) == 204);
    snprintf(path, sizeof path, "/.idream/location?since=%lu", loc + 50);
    t = now();
    CHECK(get(path) == 200 && now() - t < 1);
    t = now();
    CHECK(get("/.idream/clipboard?since=9223372036854775807") == 204 && strstr(all, "X-Henge-Seq: 0\r\n") && now() - t < 1);
    hv_share_set_clipboard("one");
    CHECK(get("/.idream/clipboard?since=0") == 200 && !strcmp(body, "one") && strstr(all, "X-Henge-Seq: 1\r\n"));

    /* The report. */
    CHECK(hv_share_setup_status() == NULL);
    CHECK(hv_share_setup_seen() >= 0 && hv_share_setup_seen() < 5);
    static const char report[] = "setup: done\ntouch: PASS\x01\x1b[2J\r\n";
    CHECK(ask("PUT", "/.idream/setup-status", report, sizeof report - 1) == 204);
    char *s = hv_share_setup_status();
    CHECK(s && !strcmp(s, "setup: done\ntouch: PASS  [2J \n"));
    free(s);
    char *big = malloc(1 << 20);
    memset(big, 'x', 1 << 20);
    CHECK(ask("PUT", "/.idream/setup-status", big, 1 << 20) == 413 && ask("PUT", "/.idream/setup-status", big, 4097) == 413);
    s = hv_share_setup_status();
    CHECK(s && !strncmp(s, "setup: done\n", 12));
    free(s);
    CHECK(ask("PUT", "/.idream/setup-status", big, 4096) == 204);
    s = hv_share_setup_status();
    CHECK(s && strlen(s) == 4096);
    free(s);
    free(big);
    CHECK(get("/.idream/setup-status") == 404 && ask("PUT", "/.idream/settings", "x", 1) == 404);

    /* The next Mac starts with a clean slate. */
    CHECK(hv_share_start(dir, sock, agent) == 0);
    CHECK(hv_share_setup_status() == NULL && hv_share_setup_seen() == -1);

    /* The files for a new Mac: launchd's is small, and asks nobody but the emulator. */
    const char *daemon = hv_share_setup_daemon_plist();
    CHECK(strlen(daemon) < 1500 && strlen(hv_share_touch_flag_plist()) < 500);
    CHECK(strstr(daemon, "<string>com.idream.setup</string>") && strstr(hv_share_touch_flag_plist(), "SupportExternalTouchscreen"));
    const char *url = strstr(daemon, " http");
    CHECK(url && !strncmp(url, " http://10.0.2.4/.idream/setup;", 31) && !strstr(url + 1, " http"));

    char rm[96];
    snprintf(rm, sizeof rm, "rm -r '%s'", dir);
    if (system(rm) != 0) {}
    printf("share setup: %d checks, %d failed\n", checks, failures);
    return failures != 0;
}
