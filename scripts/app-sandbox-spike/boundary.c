#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
extern char **environ;

int main(int argc, char *argv[]) {
  if (argc != 2) return 64;
  fprintf(stderr, "entered_main=yes\n");
  int descriptor = open(argv[1], O_RDONLY);
  fprintf(stderr, "outside_file_read=%s\n", descriptor >= 0 ? "allowed" : strerror(errno));
  if (descriptor >= 0) close(descriptor);
  char *arguments[] = {"/bin/sh", "-c", "echo system_shell=yes", NULL};
  pid_t child;
  int result = posix_spawn(&child, arguments[0], NULL, NULL, arguments, environ);
  if (result != 0) {
    fprintf(stderr, "shell_spawn=%s\n", strerror(result));
    return 1;
  }
  int status;
  if (waitpid(child, &status, 0) < 0) {
    fprintf(stderr, "shell_wait=%s\n", strerror(errno));
    return 1;
  }
  return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
