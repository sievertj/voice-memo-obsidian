/*
 * VoiceMemoWatcher: minimal least-privilege TCC wrapper for macOS.
 *
 * Granting Full Disk Access only to this compiled binary (packaged as
 * VoiceMemoWatcher.app) avoids granting FDA to /bin/bash, Terminal, or any
 * GUI application. This process executes only $HOME/.local/bin/voice-memo-watcher.sh
 * and stays alive as the TCC responsible parent until the script finishes.
 */

#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef PATH_MAX
#define PATH_MAX 4096
#endif

int main(void) {
    const char *home = getenv("HOME");
    if (home == NULL || home[0] != '/') {
        fprintf(stderr, "VoiceMemoWatcher: HOME environment variable is missing or invalid\n");
        return 1;
    }

    char script_path[PATH_MAX];
    int written = snprintf(script_path, sizeof(script_path), "%s/.local/bin/voice-memo-watcher.sh", home);
    if (written < 0 || (size_t)written >= sizeof(script_path)) {
        fprintf(stderr, "VoiceMemoWatcher: watcher script path exceeds PATH_MAX\n");
        return 1;
    }

    char *const args[] = {"/bin/bash", script_path, NULL};
    pid_t pid = fork();
    if (pid < 0) {
        perror("fork");
        return 1;
    }
    if (pid == 0) {
        execv("/bin/bash", args);
        perror("execv");
        _exit(127);
    }

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno == EINTR) {
            continue;
        }
        perror("waitpid");
        return 1;
    }

    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return 128 + WTERMSIG(status);
    }
    return 1;
}
