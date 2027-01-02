/* LD_PRELOAD interposer that simulates slow DNS: getaddrinfo sleeps
 * SLOW_GAI_SECONDS before resolving a hostname listed in SLOW_GAI_HOSTS
 * (comma separated), and only in processes forked from the process that
 * loaded this library. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <netdb.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef int (*getaddrinfo_function)(const char *, const char *, const struct addrinfo *, struct addrinfo **);

static pid_t loading_pid = 0;

__attribute__((constructor)) static void record_loading_pid(void) { loading_pid = getpid(); }

static int slow_host(const char *node) {
  const char *hosts = getenv("SLOW_GAI_HOSTS");
  if (hosts == NULL || node == NULL || getpid() == loading_pid) return 0;

  size_t node_length = strlen(node);
  const char *entry = hosts;
  while (*entry != '\0') {
    const char *separator = strchr(entry, ',');
    size_t entry_length = separator != NULL ? (size_t)(separator - entry) : strlen(entry);
    if (entry_length == node_length && strncmp(entry, node, node_length) == 0) return 1;
    if (separator == NULL) break;
    entry = separator + 1;
  }
  return 0;
}

int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
  getaddrinfo_function real_getaddrinfo = (getaddrinfo_function)dlsym(RTLD_NEXT, "getaddrinfo");
  if (real_getaddrinfo == NULL) return EAI_SYSTEM;

  if (slow_host(node)) {
    const char *seconds = getenv("SLOW_GAI_SECONDS");
    sleep(seconds != NULL ? (unsigned int)strtoul(seconds, NULL, 10) : 15);
  }
  return real_getaddrinfo(node, service, hints, res);
}
