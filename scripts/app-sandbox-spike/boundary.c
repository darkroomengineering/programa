#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
extern char **environ;

static int run(const char *label, char *const arguments[]) {
  pid_t child;
  int result = posix_spawn(&child, arguments[0], NULL, NULL, arguments, environ);
  if (result != 0) {
    fprintf(stderr, "%s_spawn=%s\n", label, strerror(result));
    return 1;
  }
  int status;
  if (waitpid(child, &status, 0) < 0) {
    fprintf(stderr, "%s_wait=%s\n", label, strerror(errno));
    return 1;
  }
  result = WIFEXITED(status) ? WEXITSTATUS(status) : 1;
  fprintf(stderr, "%s_exit=%d\n", label, result);
  return result;
}

int main(int argc, char *argv[]) {
  if (argc != 2 && argc != 3) return 64;
  fprintf(stderr, "entered_main=yes\n");
  int descriptor = open(argv[1], O_RDONLY);
  fprintf(stderr, "outside_file_read=%s\n", descriptor >= 0 ? "allowed" : strerror(errno));
  if (descriptor >= 0) close(descriptor);
  char *shell[] = {"/bin/sh", "-c",
                   "echo system_shell=yes; "
                   "if (IFS= read -r line < \"$1\") 2>/dev/null; "
                   "then echo child_outside_file_read=allowed; "
                   "else echo child_outside_file_read=denied; fi",
                   "boundary", argv[1], NULL};
  int result = run("system_shell", shell);
  if (argc == 3) {
    char *tool[] = {argv[2], NULL};
    run("outside_tool", tool);
  }
  return result;
}
