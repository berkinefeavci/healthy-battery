#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/select.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "ClientSignature.h"

// Bumped whenever the installed root helper must be replaced; the app compares `--version`.
// 3: a Developer ID helper answers only the app signed by its own team (ClientSignature.h).
// 4: "S" requests: keep running with the lid closed (pmset disablesleep) under a renewable lease.
#define POWER_MODE_HELPER_VERSION 4

#define HELPER_PATH "/Library/PrivilegedHelperTools/io.github.berkinefeavci.cellkeep.powermode"
#define SOCKET_PATH "/var/run/io.github.berkinefeavci.cellkeep.powermode.sock"
#define STATE_DIR "/Library/Application Support/CellkeepPowerMode"
#define CLIENT_FILE STATE_DIR "/client"
// Present while this helper holds `pmset disablesleep 1`; a restarted daemon (reboot, reinstall,
// crash) finds it and turns sleep back on, so the setting never outlives the session that asked for it.
#define SLEEP_MARKER STATE_DIR "/sleep-disabled"
#define SLEEP_LEASE_MIN 30
#define SLEEP_LEASE_MAX 3600

// Monotonic deadline (seconds) of the current lid-closed lease; 0 = not held. The app renews the
// lease while its session runs; if the app quits or crashes, the lease runs out and sleep returns.
static long sleep_deadline = 0;

static int valid_mode(int mode) { return mode >= 0 && mode <= 2; }
static int valid_source(char source) { return source == 'A' || source == 'B' || source == 'C'; }
static char *source_flag(char source) {
    if (source == 'B') return "-b";
    if (source == 'C') return "-c";
    if (source == 'A') return "-a";
    return NULL;
}

static int valid_request(const char *request, char *source, int *mode) {
    char extra;
    return sscanf(request, "M %c %d %c", source, mode, &extra) == 2 && valid_source(*source) && valid_mode(*mode);
}

/// "S 1 <lease seconds>" holds disablesleep for the lease; "S 0 0" releases it.
static int valid_sleep_request(const char *request, int *on, int *lease) {
    char extra;
    if (sscanf(request, "S %d %d %c", on, lease, &extra) != 2) return 0;
    if (*on == 0) return *lease == 0;
    return *on == 1 && *lease >= SLEEP_LEASE_MIN && *lease <= SLEEP_LEASE_MAX;
}

static long monotonic_seconds(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (long)now.tv_sec;
}

static int authorize_uid(uid_t uid) {
    if (geteuid() != 0) return 4;
    if (mkdir("/Library/Application Support", 0755) && errno != EEXIST) return 4;
    if (mkdir(STATE_DIR, 0755) && errno != EEXIST) return 4;
    struct stat state;
    if (lstat(STATE_DIR, &state) || !S_ISDIR(state.st_mode) || state.st_uid != 0 || (state.st_mode & 022)) return 4;
    int fd = open(CLIENT_FILE, O_CREAT | O_WRONLY | O_TRUNC | O_NOFOLLOW, 0600);
    if (fd < 0) return 4;
    int result = write(fd, &uid, sizeof(uid)) == sizeof(uid) && !fsync(fd) ? 0 : 4;
    close(fd);
    return result;
}

static int trusted_client(int socket_fd) {
    uid_t uid = 0, gid = 0, expected = 0;
    if (getpeereid(socket_fd, &uid, &gid)) return 0;
    int fd = open(CLIENT_FILE, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return 0;
    struct stat state;
    int trusted = !fstat(fd, &state) && S_ISREG(state.st_mode) && state.st_uid == 0 && !(state.st_mode & 022) &&
        state.st_size == (off_t)sizeof(expected) && read(fd, &expected, sizeof(expected)) == sizeof(expected) && expected == uid;
    close(fd);
    return trusted && cs_client_ok(socket_fd);
}

static int run_pmset(char *flag, char *setting, char *value) {
    if (geteuid() != 0) return 4;
    char *arguments[] = {"/usr/bin/pmset", flag, setting, value, NULL};
    pid_t child = fork();
    if (child == 0) {
        int sink = open("/dev/null", O_RDWR);
        if (sink >= 0) { dup2(sink, STDOUT_FILENO); dup2(sink, STDERR_FILENO); }
        execv(arguments[0], arguments);
        _exit(127);
    }
    int status = 4;
    if (child > 0 && waitpid(child, &status, 0) == child && WIFEXITED(status)) return WEXITSTATUS(status);
    return 4;
}

static int apply_mode(char source, int mode) {
    if (geteuid() != 0 || !valid_source(source) || !valid_mode(mode)) return 4;
    char mode_text[2] = {(char)('0' + mode), '\0'};
    return run_pmset(source_flag(source), "powermode", mode_text);
}

static int set_sleep_disabled(int on) {
    int result = run_pmset("-a", "disablesleep", on ? "1" : "0");
    if (result == 0 && on) {
        int fd = open(SLEEP_MARKER, O_CREAT | O_WRONLY | O_TRUNC | O_NOFOLLOW, 0600);
        if (fd >= 0) close(fd);
    } else if (result == 0) {
        unlink(SLEEP_MARKER);
    }
    return result;
}

static int apply_sleep(int on, int lease) {
    if (!on) {
        sleep_deadline = 0;
        return set_sleep_disabled(0);
    }
    // Renewals only move the deadline; pmset is written once per lease.
    int result = sleep_deadline ? 0 : set_sleep_disabled(1);
    if (result == 0) sleep_deadline = monotonic_seconds() + lease;
    return result;
}

static int open_server(void) {
    int server = socket(AF_UNIX, SOCK_STREAM, 0);
    if (server < 0) return -1;
    fcntl(server, F_SETFD, FD_CLOEXEC);
    struct sockaddr_un address = {0};
    address.sun_family = AF_UNIX;
    if (strlen(SOCKET_PATH) >= sizeof(address.sun_path)) { close(server); return -1; }
    memcpy(address.sun_path, SOCKET_PATH, strlen(SOCKET_PATH) + 1);
    unlink(SOCKET_PATH);
    if (bind(server, (struct sockaddr *)&address, sizeof(address)) || chmod(SOCKET_PATH, 0666) || listen(server, 4)) {
        close(server); return -1;
    }
    signal(SIGPIPE, SIG_IGN);
    return server;
}

static void serve(int server) {
    int client = accept(server, NULL, NULL);
    if (client < 0) return;
    fcntl(client, F_SETFD, FD_CLOEXEC);
    struct timeval limit = {2, 0};
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof(limit));
    if (!trusted_client(client)) { dprintf(client, "4\n"); close(client); return; }
    char request[24] = {0};
    ssize_t count = read(client, request, sizeof(request) - 1);
    char source = '\0';
    int mode = -1, on = -1, lease = -1;
    int result = 2;
    if (count > 0 && valid_request(request, &source, &mode)) result = apply_mode(source, mode);
    else if (count > 0 && valid_sleep_request(request, &on, &lease)) result = apply_sleep(on, lease);
    dprintf(client, "%d\n", result);
    close(client);
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--version")) {
        printf("%d\n", POWER_MODE_HELPER_VERSION);
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "--self-test")) {
        char source = '\0';
        int mode = -1;
        if (!valid_request("M B 0\n", &source, &mode) || source != 'B' || mode != 0 ||
            !valid_request("M C 2\n", &source, &mode) || source != 'C' || mode != 2 ||
            !valid_request("M A 1\n", &source, &mode) || source != 'A' || mode != 1 ||
            valid_request("M X 1\n", &source, &mode) || valid_request("M B 3\n", &source, &mode) ||
            valid_request("M 1\n", &source, &mode) || valid_request("M B 1 extra\n", &source, &mode) ||
            strcmp(source_flag('B'), "-b") || strcmp(source_flag('C'), "-c") ||
            strcmp(source_flag('A'), "-a") || source_flag('X')) return 1;
        int on = -1, lease = -1;
        if (!valid_sleep_request("S 1 180\n", &on, &lease) || on != 1 || lease != 180 ||
            !valid_sleep_request("S 0 0\n", &on, &lease) || on != 0 ||
            valid_sleep_request("S 1 0\n", &on, &lease) || valid_sleep_request("S 1 29\n", &on, &lease) ||
            valid_sleep_request("S 1 3601\n", &on, &lease) || valid_sleep_request("S 0 5\n", &on, &lease) ||
            valid_sleep_request("S 2 60\n", &on, &lease) || valid_sleep_request("S 1 60 x\n", &on, &lease) ||
            valid_sleep_request("S 1\n", &on, &lease) || valid_request("S 1 60\n", &source, &mode)) return 1;
        if (cs_self_test()) return 1;
        puts("Power mode helper: fixed allowlist and caller-requirement assertions passed; no system write.");
        return 0;
    }
    if (argc == 3 && !strcmp(argv[1], "--authorize-uid")) {
        char *tail = NULL;
        long uid = strtol(argv[2], &tail, 10);
        return *argv[2] && !*tail && uid >= 0 && uid <= INT_MAX ? authorize_uid((uid_t)uid) : 2;
    }
    if (argc != 2 || strcmp(argv[1], "--daemon") || geteuid() != 0) return 2;
    cs_load_requirement("power-mode");
    // A marker left by a previous run means sleep is still disabled with nobody renewing it.
    if (!access(SLEEP_MARKER, F_OK)) set_sleep_disabled(0);
    int server = open_server();
    if (server < 0) return 4;
    for (;;) {
        struct timeval wait = {0, 0}, *timeout = NULL;
        if (sleep_deadline) {
            long left = sleep_deadline - monotonic_seconds();
            if (left <= 0) {
                if (set_sleep_disabled(0) == 0) sleep_deadline = 0;
                else sleep_deadline = monotonic_seconds() + 5;  // pmset failed; try again shortly
                continue;
            }
            wait.tv_sec = left;
            timeout = &wait;
        }
        fd_set ready;
        FD_ZERO(&ready);
        FD_SET(server, &ready);
        if (select(server + 1, &ready, NULL, NULL, timeout) > 0) serve(server);
    }
}
