// paint: run a TUI in a 120x40 pty, answer the terminal queries it sends, and
// exit when the first frame is painted. The elapsed time is what hyperfine
// measures in `just compare FILE`.
//
// Terminal replies cover the queries skink, leaf, and glow send at startup:
// foreground/background/cursor (OSC 10/11/12), palette (OSC 4), device
// attributes, cursor position and status, cell size, kitty keyboard and
// graphics queries, and color-scheme queries. Set PAINT_VERBOSE=1 to print
// first-byte and first-frame times in milliseconds.

#define _GNU_SOURCE
#include <ctype.h>
#include <fcntl.h>
#include <poll.h>
#include <pty.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static void reply(int fd, const char *text) {
    ssize_t n = write(fd, text, strlen(text));
    (void)n;
}

static void reply_palette(int fd, const char *index) {
    char buf[96];
    snprintf(buf, sizeof buf, "\033]4;%s;rgb:8080/8080/8080\033\\", index);
    reply(fd, buf);
}

struct state {
    int fd;
    int mode; // 0 normal, 1 esc, 2 csi, 3 osc, 4 apc, 5 dcs, 6 string terminator
    int seq;
    char buf[4096];
    int len;
    bool content;
    bool frame_end;
    double first_ms;
    double last_ms;
    long bytes;
};

static void handle_csi(struct state *s) {
    s->buf[s->len] = 0;
    if (s->len == 0) return;
    char final = s->buf[s->len - 1];
    char *params = s->buf;
    params[s->len - 1] = 0;
    if (final == 'u' && strchr(params, '?')) reply(s->fd, "\033[?0u");
    else if (final == 'c') reply(s->fd, "\033[?62;22c");
    else if (final == 'n' && strcmp(params, "6") == 0) reply(s->fd, "\033[1;1R");
    else if (final == 'n' && strcmp(params, "5") == 0) reply(s->fd, "\033[0n");
    else if (final == 'n' && strcmp(params, "?996") == 0) reply(s->fd, "\033[?997;1n");
    else if (final == 't' && strcmp(params, "16") == 0) reply(s->fd, "\033[6;16;8t");
    else if (final == 'q' && strcmp(params, ">0") == 0) reply(s->fd, "\033P>|ghostty 1.0\033\\");
    else if (final == 'l' && strstr(params, "?2026")) s->frame_end = true;
}

static void handle_osc(struct state *s) {
    s->buf[s->len] = 0;
    char *p = s->buf;
    if (strncmp(p, "10;?", 4) == 0) reply(s->fd, "\033]10;rgb:c5c5/c8c8/c6c6\033\\");
    else if (strncmp(p, "11;?", 4) == 0) reply(s->fd, "\033]11;rgb:1d1d/1f1f/2121\033\\");
    else if (strncmp(p, "12;?", 4) == 0) reply(s->fd, "\033]12;rgb:c5c5/c8c8/c6c6\033\\");
    else if (strncmp(p, "4;", 2) == 0) {
        char *semi = strchr(p + 2, ';');
        if (semi) {
            *semi = 0;
            reply_palette(s->fd, p + 2);
        }
    }
}

static void handle_apc(struct state *s) {
    s->buf[s->len] = 0;
    if (!strstr(s->buf, "a=q")) return;
    char id[32] = "1";
    char *ip = strstr(s->buf, "i=");
    if (ip) {
        ip += 2;
        int i = 0;
        while (isdigit((unsigned char)ip[i]) && i < 30) {
            id[i] = ip[i];
            i++;
        }
        id[i] = 0;
    }
    char out[128];
    snprintf(out, sizeof out, "\033_Gi=%s;OK\033\\", id);
    reply(s->fd, out);
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: paint command [args...]\n");
        return 2;
    }
    struct winsize ws = { .ws_row = 40, .ws_col = 120, .ws_xpixel = 1200, .ws_ypixel = 800 };
    int master = -1;
    pid_t pid = forkpty(&master, NULL, NULL, &ws);
    if (pid < 0) {
        perror("forkpty");
        return 2;
    }
    if (pid == 0) {
        setenv("TERM", "xterm-256color", 1);
        setenv("COLORTERM", "truecolor", 1);
        execvp(argv[1], &argv[1]);
        perror("execvp");
        _exit(127);
    }
    fcntl(master, F_SETFL, O_NONBLOCK);
    struct state s = { .fd = master };
    double start = now_ms();
    for (;;) {
        if (now_ms() - start > 12000.0) {
            kill(-pid, SIGKILL);
            kill(pid, SIGKILL);
            return 3;
        }
        struct pollfd pfd = { .fd = master, .events = POLLIN };
        int ready = poll(&pfd, 1, 1);
        if (ready > 0 && (pfd.revents & POLLIN)) {
            char chunk[65536];
            ssize_t n = read(master, chunk, sizeof chunk);
            if (n <= 0) break;
            double now = now_ms();
            if (!s.first_ms) s.first_ms = now;
            s.last_ms = now;
            s.bytes += n;
            for (ssize_t i = 0; i < n; i++) {
                unsigned char c = (unsigned char)chunk[i];
                switch (s.mode) {
                case 0:
                    if (c == 0x1b) s.mode = 1;
                    else if (c >= 0x20 && c != 0x7f) s.content = true;
                    break;
                case 1:
                    if (c == '[') { s.mode = 2; s.len = 0; }
                    else if (c == ']') { s.mode = 3; s.seq = 3; s.len = 0; }
                    else if (c == '_') { s.mode = 4; s.seq = 4; s.len = 0; }
                    else if (c == 'P') { s.mode = 5; s.seq = 5; s.len = 0; }
                    else if (c == 0x1b) s.mode = 1;
                    else s.mode = 0;
                    break;
                case 2:
                    if (s.len < (int)sizeof(s.buf) - 1) s.buf[s.len++] = (char)c;
                    if (c >= 0x40 && c <= 0x7e) { handle_csi(&s); s.mode = 0; }
                    break;
                case 3:
                    if (c == 0x07) { handle_osc(&s); s.mode = 0; }
                    else if (c == 0x1b) s.mode = 6;
                    else if (s.len < (int)sizeof(s.buf) - 1) s.buf[s.len++] = (char)c;
                    break;
                case 4:
                    if (c == 0x1b) s.mode = 6;
                    else if (s.len < (int)sizeof(s.buf) - 1) s.buf[s.len++] = (char)c;
                    break;
                case 5:
                    if (c == 0x1b) s.mode = 6;
                    else if (s.len < (int)sizeof(s.buf) - 1) s.buf[s.len++] = (char)c;
                    break;
                case 6:
                    if (c == '\\') {
                        if (s.seq == 3) handle_osc(&s);
                        else if (s.seq == 4) handle_apc(&s);
                    }
                    s.mode = 0;
                    break;
                }
            }
            if (s.content && s.frame_end) break;
            if (s.content && now - s.last_ms > 12.0) break;
        }
        if (s.content && s.last_ms > 0 && now_ms() - s.last_ms > 12.0 && !s.frame_end) break;
    }
    kill(-pid, SIGKILL);
    kill(pid, SIGKILL);
    int status;
    waitpid(pid, &status, 0);
    if (getenv("PAINT_VERBOSE")) {
        fprintf(stderr, "first=%.2fms settled=%.2fms bytes=%ld\n",
                s.first_ms - start, s.last_ms - start, s.bytes);
    }
    return s.content ? 0 : 4;
}
