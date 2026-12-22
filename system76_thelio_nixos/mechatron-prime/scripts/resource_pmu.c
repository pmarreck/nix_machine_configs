/* One user-mode instructions counter on the controlling worker and new children.
 * stdin is a lifetime pipe; EOF ends the sample. Never run a workload here. */
#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <linux/perf_event.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    char *end;
    if (argc != 2) return 2;
    long wanted = strtol(argv[1], &end, 10);
    if (end == argv[1] || *end || wanted <= 1) return 2;
    if (prctl(PR_SET_PDEATHSIG, SIGTERM) < 0 || wanted != getppid()) return 2;

    struct perf_event_attr attr = {
        .type = PERF_TYPE_HARDWARE,
        .size = sizeof(attr),
        .config = PERF_COUNT_HW_INSTRUCTIONS,
        .read_format = PERF_FORMAT_TOTAL_TIME_ENABLED | PERF_FORMAT_TOTAL_TIME_RUNNING,
        .inherit = 1,
        .exclude_kernel = 1,
        .exclude_hv = 1,
    };
    int fd = (int)syscall(SYS_perf_event_open, &attr, wanted, -1, -1,
                         PERF_FLAG_FD_CLOEXEC);
    if (fd < 0) printf("unavailable %d\n", errno);
    else puts("ready");
    if (fflush(stdout) == EOF) return 1;

    char unused;
    ssize_t stop;
    do { stop = read(STDIN_FILENO, &unused, 1); } while (stop < 0 && errno == EINTR);
    if (fd < 0 || stop != 0) return stop == 0 ? 0 : 1;

    uint64_t values[3];
    if (ioctl(fd, PERF_EVENT_IOC_DISABLE, 0) < 0) {
        printf("unavailable %d\n", errno);
    } else {
        ssize_t n;
        do { n = read(fd, values, sizeof(values)); } while (n < 0 && errno == EINTR);
        if (n == (ssize_t)sizeof(values))
            printf("result %" PRIu64 " %" PRIu64 " %" PRIu64 "\n",
                   values[0], values[1], values[2]);
        else printf("unavailable %d\n", n < 0 ? errno : EIO);
    }
    close(fd);
    return fflush(stdout) == EOF;
}
