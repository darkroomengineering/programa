// Stands in for Claude Code in scripts/run-phone-harness.sh. It has to be a compiled program named
// `claude`: Programa checks the name of the process in the foreground of the terminal.
//
//   claude bash <record> <command>          asks to run a command
//   claude edit <record> <file>             asks to edit a file
//   claude ask <record> <question> <a> <b>  asks a question with two options
//   claude menu <record>                    shows a menu that no hook reports, as /model does
//   claude listen <record>                  waits for messages, as after a finished turn
//   claude work <record>                    works on a turn
//
// It reports each state through the real `programa claude-hook`, in the order Claude Code fires its
// hooks. Its process id goes to <record>.pid at once and to <record>.ready once the state is reported. Every
// byte the terminal sends it goes to <record> as it arrives. What ended it goes to <record>.result: "allowed",
// "denied", "picked N", "escape" or "stopped" (SIGTERM). A key its menu has no use for is recorded and ignored,
// and so is everything inside a bracketed paste.

#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

static volatile sig_atomic_t stopped;

static void stop(int signal) {
    (void)signal;
    stopped = 1;
}

static int hook(const char *event, const char *fields) {
    const char *cli = getenv("PROGRAMA_BUNDLED_CLI_PATH");
    char command[4096], cwd[1024];
    if (!cli || !getcwd(cwd, sizeof cwd) ||
        snprintf(command, sizeof command, "'%s' claude-hook %s >/dev/null", cli, event) >= (int)sizeof command) {
        return -1;
    }
    FILE *input = popen(command, "w");
    if (!input) return -1;
    fprintf(input, "{\"session_id\":\"phone-harness-%d\",\"cwd\":\"%s\"%s}", getpid(), cwd, fields);
    return pclose(input);
}

static int notify(const char *tool) {
    char fields[256];
    snprintf(fields, sizeof fields,
        ",\"notification_type\":\"permission_prompt\",\"message\":\"Claude needs your permission to use %s\"", tool);
    return hook("notification", fields);
}

static void write_file(const char *record, const char *suffix, const char *text) {
    char path[1024];
    snprintf(path, sizeof path, "%s%s", record, suffix);
    FILE *file = fopen(path, "w");
    if (!file) {
        perror("claude: record");
        return;
    }
    fprintf(file, "%s\n", text);
    fclose(file);
}

// Reads one byte and records it. 1 when there is one, 0 when none came within `wait` milliseconds (-1: no
// limit), -1 when the terminal is gone or SIGTERM came.
static int next_byte(int keys, int wait, unsigned char *byte) {
    struct pollfd terminal = {.fd = STDIN_FILENO, .events = POLLIN};
    int ready;
    // In slices, so a SIGTERM that lands just before the wait still ends it.
    do ready = poll(&terminal, 1, wait < 0 ? 500 : wait);
    while (ready == 0 && wait < 0 && !stopped);
    if (stopped || ready < 0) return -1;
    if (ready == 0) return 0;
    if (read(STDIN_FILENO, byte, 1) != 1) return -1;
    if (write(keys, byte, 1) != 1) perror("claude: record");
    return 1;
}

// Reads one key. An escape sequence is no key: it sets *key to 0, and the paste markers also set *pasting.
// An ESC with nothing right behind it is the Esc key. Returns what next_byte does.
static int next_key(int keys, int *pasting, unsigned char *key) {
    int status = next_byte(keys, -1, key);
    if (status != 1 || *key != 0x1b) return status;
    unsigned char byte;
    status = next_byte(keys, 50, &byte);
    if (status != 1) return status < 0 ? status : 1;
    *key = 0;
    if (byte != '[') return 1;
    char sequence[16];
    size_t length = 0;
    // Parameters, then one final byte from @ to ~.
    while ((status = next_byte(keys, 50, &byte)) == 1) {
        if (length < sizeof sequence - 1) sequence[length++] = (char)byte;
        if (byte >= 0x40 && byte <= 0x7e) break;
    }
    if (status < 0) return status;
    sequence[length] = 0;
    if (!strcmp(sequence, "200~")) *pasting = 1;
    if (!strcmp(sequence, "201~")) *pasting = 0;
    return 1;
}

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "";
    int arguments = !strcmp(mode, "ask") ? 3 : !strcmp(mode, "bash") || !strcmp(mode, "edit") ? 1 : 0;
    int known = arguments || !strcmp(mode, "menu") || !strcmp(mode, "listen") || !strcmp(mode, "work");
    // The arguments go into JSON as they are.
    for (int i = 2; i < argc; i++) known = known && !strpbrk(argv[i], "\"\\");
    if (!known || argc != 3 + arguments) {
        fprintf(stderr, "usage: claude <mode> <record> [arguments without quotes or backslashes]\n");
        return 2;
    }
    const char *record = argv[2];
    char pid[16], tool[2048] = "", result[32] = "";
    snprintf(pid, sizeof pid, "%d", getpid());
    setenv("PROGRAMA_CLAUDE_PID", pid, 1);

    struct termios original, raw;
    int keys = open(record, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0600);
    if (keys < 0 || tcgetattr(STDIN_FILENO, &original) != 0) {
        perror("claude");
        return 1;
    }
    raw = original;
    raw.c_lflag &= ~(tcflag_t)(ICANON | ECHO);
    raw.c_iflag &= ~(tcflag_t)ICRNL;
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);
    // SIGTERM has to end the wait for a key.
    struct sigaction action = {.sa_handler = stop};
    sigaction(SIGTERM, &action, NULL);
    write_file(record, ".pid", pid);
    // Bracketed paste, which Claude Code turns on too: a pasted message keeps its line breaks.
    printf("\033[?2004h");

    int failed = hook("session-start", ",\"source\":\"startup\"");
    if (strcmp(mode, "listen")) failed |= hook("prompt-submit", ",\"prompt\":\"harness\"");
    if (!strcmp(mode, "bash")) {
        snprintf(tool, sizeof tool, ",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"%s\"}", argv[3]);
        failed |= hook("permission-request", tool);
        printf("Bash command\n\n  %s\n\nDo you want to proceed?\n> 1. Yes\n  2. No\n", argv[3]);
        fflush(stdout);
        failed |= notify("Bash");
    } else if (!strcmp(mode, "edit")) {
        snprintf(tool, sizeof tool, ",\"tool_name\":\"Edit\",\"tool_input\":{\"file_path\":\"%s\"}", argv[3]);
        failed |= hook("permission-request", tool);
        printf("Edit file\n\n  %s\n\nDo you want to make this edit?\n> 1. Yes\n  2. No\n", argv[3]);
        fflush(stdout);
        failed |= notify("Edit");
    } else if (!strcmp(mode, "ask")) {
        snprintf(tool, sizeof tool,
            ",\"tool_name\":\"AskUserQuestion\",\"tool_input\":{\"questions\":[{\"question\":\"%s\","
            "\"options\":[{\"label\":\"%s\"},{\"label\":\"%s\"}]}]}", argv[3], argv[4], argv[5]);
        failed |= hook("pre-tool-use", tool);
        printf("%s\n\n> 1. %s\n  2. %s\n", argv[3], argv[4], argv[5]);
        fflush(stdout);
        failed |= notify("AskUserQuestion");
    } else if (!strcmp(mode, "menu")) {
        printf("Select a model\n\n\u276f 1. Harness Large\n  2. Harness Small\n\nEsc to cancel\n");
    } else if (!strcmp(mode, "listen")) {
        failed |= hook("stop", "");
        printf("Waiting for a message.\n");
    } else {
        printf("Working.\n");
    }
    fflush(stdout);
    if (failed) snprintf(result, sizeof result, "hook failed");
    else write_file(record, ".ready", pid);

    int pasting = 0;
    while (!*result) {
        unsigned char key;
        if (next_key(keys, &pasting, &key) != 1) {
            snprintf(result, sizeof result, stopped ? "stopped" : "no terminal");
            break;
        }
        if (pasting || !key) continue;
        int asks = !strcmp(mode, "bash") || !strcmp(mode, "edit");
        // Return takes the highlighted first choice.
        if (asks && (key == '1' || key == '\r')) snprintf(result, sizeof result, "allowed");
        else if (asks && (key == '2' || key == 0x1b)) snprintf(result, sizeof result, "denied");
        else if (!strcmp(mode, "ask") && (key == '1' || key == '2')) snprintf(result, sizeof result, "picked %c", key);
        else if (!strcmp(mode, "menu") && key == 0x1b) snprintf(result, sizeof result, "escape");
    }

    // An answer is one key. Anything right behind it would reach the shell, so it is recorded with the answer.
    unsigned char extra;
    for (int left = 64; left > 0 && !stopped && next_byte(keys, 500, &extra) == 1; left--) {}

    // Erases its menu, as Claude Code does. The app reads a menu left on the screen as an open prompt.
    printf("\033[?2004l\033[H\033[Jclaude: %s\n", result);
    fflush(stdout);
    tcsetattr(STDIN_FILENO, TCSANOW, &original);
    if (*tool) hook("post-tool-use", tool);
    hook("stop", "");
    hook("session-end", ",\"reason\":\"other\"");
    // Last, so the script goes on once the app has heard everything.
    write_file(record, ".result", result);
    return 0;
}
