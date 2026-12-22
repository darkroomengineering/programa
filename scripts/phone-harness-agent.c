// Stands in for Claude Code in scripts/run-phone-harness.sh. It has to be a compiled program named
// `claude`: Programa checks the name of the process in the foreground of the terminal.
//
//   claude <command> <answer-file>
//
// It reports a permission request for <command> through the real `programa claude-hook`, in the order
// Claude Code fires its hooks, waits for one key like Claude's menu does, and writes what it got to
// <answer-file>: "allowed", "denied" or the key's code.

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

static int hook(const char *event, const char *fields) {
    const char *cli = getenv("PROGRAMA_BUNDLED_CLI_PATH");
    char command[4096];
    if (!cli || snprintf(command, sizeof command, "'%s' claude-hook %s >/dev/null", cli, event) >= (int)sizeof command) {
        return -1;
    }
    FILE *input = popen(command, "w");
    if (!input) return -1;
    fprintf(input, "{\"session_id\":\"phone-harness-%d\"%s}", getpid(), fields);
    return pclose(input);
}

int main(int argc, char **argv) {
    // The command goes into JSON as it is.
    if (argc != 3 || strpbrk(argv[1], "\"\\")) {
        fprintf(stderr, "usage: claude <command without quotes or backslashes> <answer-file>\n");
        return 2;
    }
    char pid[16], tool[2048];
    snprintf(pid, sizeof pid, "%d", getpid());
    setenv("PROGRAMA_CLAUDE_PID", pid, 1);
    snprintf(tool, sizeof tool, ",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"%s\"}", argv[1]);

    struct termios original, raw;
    if (tcgetattr(STDIN_FILENO, &original) != 0) {
        perror("claude: tcgetattr");
        return 1;
    }
    raw = original;
    raw.c_lflag &= ~(tcflag_t)(ICANON | ECHO);
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);

    int failed = hook("session-start", ",\"source\":\"startup\"") | hook("permission-request", tool);
    printf("Bash command\n\n  %s\n\nDo you want to proceed?\n> 1. Yes\n  2. No\n", argv[1]);
    fflush(stdout);
    failed |= hook("notification",
        ",\"notification_type\":\"permission_prompt\",\"message\":\"Claude needs your permission to use Bash\"");

    unsigned char key = 0;
    ssize_t count = failed ? 0 : read(STDIN_FILENO, &key, 1);
    tcsetattr(STDIN_FILENO, TCSANOW, &original);

    char answer[32];
    if (failed) snprintf(answer, sizeof answer, "hook failed");
    else if (count != 1) snprintf(answer, sizeof answer, "no key");
    else if (key == '1') snprintf(answer, sizeof answer, "allowed");
    else if (key == 0x1b) snprintf(answer, sizeof answer, "denied");
    else snprintf(answer, sizeof answer, "key %d", key);

    printf("claude: %s\n", answer);
    FILE *file = fopen(argv[2], "w");
    if (!file) {
        perror("claude: answer file");
        return 1;
    }
    fprintf(file, "%s\n", answer);
    fclose(file);
    if (key == '1') hook("post-tool-use", tool);
    hook("stop", "");
    return 0;
}
