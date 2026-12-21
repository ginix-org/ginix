#define _GNU_SOURCE
#include <errno.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>
#include <unistd.h>

/*
 * etc-exec <projection> <command> [args...]
 *
 * execvp replaces this process, so the supervisor's child PID, signals
 * and inherited FDs are the daemon's own. Requires root: a non-root
 * caller fails at unshare, loudly, rather than running with the
 * wrong /etc.
 */

static void die(const char *what)
{
	fprintf(stderr, "etc-exec: %s: %s\n", what, strerror(errno));
	_exit(1);
}

int main(int argc, char **argv)
{
	if (argc < 3) {
		fprintf(stderr,
			"usage: etc-exec <projection> <command> [args...]\n");
		return 2;
	}

	if (unshare(CLONE_NEWNS) != 0)
		die("unshare mount namespace (root required?)");

	/* Propagation is its own operation: mount_change, not a mount flag. */
	if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0)
		die("make / private");

	if (mount(argv[1], "/etc", NULL, MS_BIND | MS_REC, NULL) != 0)
		die("bind projection over /etc");

	/* The projection is a store snapshot; keep the daemon from writing
	 * through the bind into the store. Live files inside it are
	 * symlinks out (e.g. to /run/...), which stay writable. */
	if (mount(NULL, "/etc", NULL, MS_BIND | MS_REMOUNT | MS_RDONLY, NULL) != 0)
		die("remount /etc read-only");

	execvp(argv[2], &argv[2]);
	perror("etc-exec: execvp");
	return 127;
}
