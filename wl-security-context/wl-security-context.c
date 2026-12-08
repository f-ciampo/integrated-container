/*
 * wl-security-context — attach a Wayland security context (security-context-v1)
 * to clients, so the compositor can hide privileged protocols from them
 * (screencopy, data-control, virtual input, layer-shell, ...).
 *
 * Two modes:
 *
 *   wl-security-context [options] PROGRAM [ARGS...]
 *       Original mode: run PROGRAM with the restricted socket bind-mounted
 *       over the normal one (in a private user+mount namespace).
 *       NOTE: this only *tags* a cooperative program. It is not a sandbox:
 *       the program keeps your files, D-Bus, etc., and when run as root it
 *       can simply umount the bind mount.
 *
 *   wl-security-context [options] -s PATH
 *       Listener mode (added): create a restricted socket at PATH, keep it
 *       working until SIGINT/SIGTERM/SIGHUP, then remove it. Meant to be
 *       bind-mounted into a real sandbox (nspawn, bwrap, ...).
 *       PATH appears atomically, only once the compositor has accepted the
 *       context, so "PATH exists" means "ready".
 *
 * Options:
 *   -s, --socket PATH       listener mode, see above
 *   -e, --engine NAME       sandbox engine name (default "wl-security-context")
 *   -a, --app-id ID         app id (default: basename of PROGRAM, or "unknown")
 *   -i, --instance-id ID    instance id (default: none)
 *   -h, --help
 *
 * Changes from upstream (github.com/OkamiW/wl-security-context, aa22e26):
 *   - added listener mode and -e/-a/-i options
 *   - fixed absolute WAYLAND_DISPLAY (used XDG_RUNTIME_DIR as the path)
 *   - fixed pidfd_open() failure path (jumped back into cleanup: double
 *     close/destroy and an endless loop)
 *   - wrap mode creates its socket in a private 0700 directory under
 *     XDG_RUNTIME_DIR instead of world-writable /dev/shm (name race)
 *   - listen() backlog SOMAXCONN instead of 0
 *   - sockets are created with umask 077 (owner-only)
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <limits.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <unistd.h>
#include <wayland-client.h>

#include "security-context-v1-protocol.h"

static int pidfd_open(pid_t pid, unsigned int flags) {
	return (int)syscall(SYS_pidfd_open, pid, flags);
}

static int write_to_fd(int fd, const char *content, ssize_t len) {
	ssize_t res;

	while (len > 0) {
		res = write(fd, content, len);
		if (res < 0 && errno == EINTR) {
			continue;
		}
		if (res <= 0) {
			if (res == 0) {
				errno = ENOSPC;
			}
			return -1;
		}
		len -= res;
		content += res;
	}

	return 0;
}

static int write_file(const char *path, const char *content) {
	int fd = open(path, O_WRONLY | O_CLOEXEC);
	if (fd < 0) {
		return -1;
	}
	int ret = write_to_fd(fd, content, strlen(content));
	close(fd);
	return ret;
}

/* Path of the compositor socket we connect to (and, in wrap mode, cover). */
static char *get_wl_socket(void) {
	const char *name = NULL, *runtime_dir = NULL;
	char *socket_path = NULL;

	name = getenv("WAYLAND_DISPLAY");
	if (!name) {
		name = "wayland-0";
	}

	if (name[0] == '/') {
		/* Upstream used runtime_dir here by mistake. */
		return strdup(name);
	}

	runtime_dir = getenv("XDG_RUNTIME_DIR");
	if (!runtime_dir || runtime_dir[0] != '/') {
		return NULL;
	}

	if (asprintf(&socket_path, "%s/%s", runtime_dir, name) == -1) {
		return NULL;
	}
	return socket_path;
}

static void registry_handle_global(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
	struct wp_security_context_manager_v1 **out = data;

	if (strcmp(interface, wp_security_context_manager_v1_interface.name) == 0) {
		*out = wl_registry_bind(registry, name, &wp_security_context_manager_v1_interface, 1);
	}
}

static void registry_handle_global_remove(void *data, struct wl_registry *registry, uint32_t name) {
	/* no-op */
}

static const struct wl_registry_listener registry_listener = {
	.global = registry_handle_global,
	.global_remove = registry_handle_global_remove,
};

struct options {
	const char *socket;      /* listener mode if set */
	const char *engine;
	const char *app_id;
	const char *instance_id;
};

/*
 * Create a listening socket at `path`, hand it to the compositor with a
 * security context attached, and return the read end of the "close" pipe.
 * The compositor keeps accepting connections on the socket until every copy
 * of that read end is closed. Returns -1 on error.
 */
static int create_context(const char *wl_socket, const char *path, const struct options *opt) {
	struct wl_display *display = NULL;
	struct wl_registry *registry = NULL;
	struct wp_security_context_manager_v1 *manager = NULL;
	struct wp_security_context_v1 *context = NULL;
	struct sockaddr_un addr = {0};
	int listen_fd = -1, sync_fds[2] = {-1, -1}, result = -1;

	if (strlen(path) >= sizeof(addr.sun_path)) {
		fprintf(stderr, "socket path too long: %s\n", path);
		return -1;
	}

	display = wl_display_connect(wl_socket);
	if (!display) {
		fprintf(stderr, "Failed to connect to %s: %s\n", wl_socket, strerror(errno));
		return -1;
	}

	registry = wl_display_get_registry(display);
	wl_registry_add_listener(registry, &registry_listener, &manager);
	if (wl_display_roundtrip(display) < 0) {
		fprintf(stderr, "wl_display_roundtrip() failed\n");
		goto out;
	}
	if (!manager) {
		fprintf(stderr, "Compositor does not support wp_security_context_manager_v1\n");
		goto out;
	}

	listen_fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (listen_fd < 0) {
		perror("socket");
		goto out;
	}
	addr.sun_family = AF_UNIX;
	snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", path);
	mode_t old_umask = umask(077);
	int bind_res = bind(listen_fd, (struct sockaddr *)&addr, sizeof(addr));
	umask(old_umask);
	if (bind_res != 0) {
		fprintf(stderr, "bind %s: %s\n", path, strerror(errno));
		goto out;
	}
	if (listen(listen_fd, SOMAXCONN) != 0) {
		perror("listen");
		goto out_unlink;
	}

	if (pipe2(sync_fds, O_CLOEXEC) < 0) {
		perror("pipe2");
		goto out_unlink;
	}

	context = wp_security_context_manager_v1_create_listener(manager, listen_fd, sync_fds[1]);
	wp_security_context_v1_set_sandbox_engine(context, opt->engine);
	if (opt->app_id) {
		wp_security_context_v1_set_app_id(context, opt->app_id);
	}
	if (opt->instance_id) {
		wp_security_context_v1_set_instance_id(context, opt->instance_id);
	}
	wp_security_context_v1_commit(context);
	wp_security_context_v1_destroy(context);
	/* A protocol error (e.g. nested context) shows up as a failed roundtrip. */
	if (wl_display_roundtrip(display) < 0) {
		fprintf(stderr, "Compositor rejected the security context\n");
		goto out_unlink;
	}

	/* The compositor holds its own copies of listen_fd and the write end. */
	close(sync_fds[1]);
	sync_fds[1] = -1;
	result = sync_fds[0];
	sync_fds[0] = -1;
	goto out;

out_unlink:
	unlink(path);
out:
	if (sync_fds[0] >= 0) close(sync_fds[0]);
	if (sync_fds[1] >= 0) close(sync_fds[1]);
	if (listen_fd >= 0) close(listen_fd);
	if (manager) wp_security_context_manager_v1_destroy(manager);
	if (registry) wl_registry_destroy(registry);
	wl_display_disconnect(display);
	return result;
}

/* ---- listener mode ------------------------------------------------------ */

static int run_listener(const char *wl_socket, const struct options *opt) {
	struct stat st;
	char *tmp_path = NULL;
	sigset_t sigs;
	int sig, keep_fd;

	/* Refuse to clobber anything that isn't a stale socket. */
	if (lstat(opt->socket, &st) == 0) {
		if (!S_ISSOCK(st.st_mode)) {
			fprintf(stderr, "%s exists and is not a socket\n", opt->socket);
			return 1;
		}
		int probe = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
		struct sockaddr_un addr = { .sun_family = AF_UNIX };
		snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", opt->socket);
		int alive = probe >= 0 && connect(probe, (struct sockaddr *)&addr, sizeof(addr)) == 0;
		if (probe >= 0) close(probe);
		if (alive) {
			fprintf(stderr, "%s is in use\n", opt->socket);
			return 1;
		}
		unlink(opt->socket);
	}

	/* Block the signals we wait for before anything can fail halfway. */
	sigemptyset(&sigs);
	sigaddset(&sigs, SIGINT);
	sigaddset(&sigs, SIGTERM);
	sigaddset(&sigs, SIGHUP);
	sigprocmask(SIG_BLOCK, &sigs, NULL);

	/* Bind to a temporary name, then rename: PATH appears only when ready. */
	if (asprintf(&tmp_path, "%s.%d.tmp", opt->socket, (int)getpid()) == -1) {
		return 1;
	}
	keep_fd = create_context(wl_socket, tmp_path, opt);
	if (keep_fd < 0) {
		free(tmp_path);
		return 1;
	}
	if (rename(tmp_path, opt->socket) != 0) {
		perror("rename");
		unlink(tmp_path);
		free(tmp_path);
		return 1;
	}
	free(tmp_path);

	/* Hold keep_fd open until told to stop. */
	while (sigwait(&sigs, &sig) != 0) {
	}

	unlink(opt->socket);
	close(keep_fd); /* compositor stops accepting new connections */
	return 0;
}

/* ---- wrap mode (upstream behaviour, with fixes) ------------------------- */

static int run_wrapped(const char *wl_socket, const struct options *opt, char **argv) {
	const char *runtime_dir = getenv("XDG_RUNTIME_DIR");
	char dir_template[PATH_MAX], *new_socket_path = NULL;
	int keep_fd, pidfd;

	if (!runtime_dir || runtime_dir[0] != '/') {
		fprintf(stderr, "XDG_RUNTIME_DIR must be set\n");
		return 1;
	}
	snprintf(dir_template, sizeof(dir_template), "%s/wl-security-context-XXXXXX", runtime_dir);
	if (!mkdtemp(dir_template)) { /* private 0700 directory */
		perror("mkdtemp");
		return 1;
	}
	if (asprintf(&new_socket_path, "%s/wayland", dir_template) == -1) {
		rmdir(dir_template);
		return 1;
	}

	keep_fd = create_context(wl_socket, new_socket_path, opt);
	if (keep_fd < 0) {
		rmdir(dir_template);
		return 1;
	}

	pidfd = pidfd_open(getpid(), 0);
	if (pidfd == -1) {
		perror("pidfd_open");
		unlink(new_socket_path);
		rmdir(dir_template);
		return 1;
	}

	pid_t child = fork();
	if (child == -1) {
		perror("fork");
		return 1;
	}

	if (child == 0) {
		/* Cleaner: wait until the wrapped program (our parent) exits. */
		if (setsid() == -1) {
			perror("setsid");
		}
		struct pollfd fds[] = { { .fd = pidfd, .events = POLLIN } };
		while (poll(fds, 1, -1) < 0 && errno == EINTR) {
		}
		unlink(new_socket_path);
		rmdir(dir_template);
		close(keep_fd);
		_exit(0);
	}

	/* Parent: becomes the wrapped program. Its copy of keep_fd is CLOEXEC,
	 * so only the cleaner keeps the socket alive. */
	close(pidfd);
	uid_t uid = getuid();
	gid_t gid = getgid();
	char map[64];

	if (unshare(CLONE_NEWUSER | CLONE_NEWNS)) {
		perror("unshare");
		return 1;
	}
	snprintf(map, sizeof(map), "%d %d 1", uid, uid);
	if (write_file("/proc/self/uid_map", map)) {
		perror("uid_map");
		return 1;
	}
	if (write_file("/proc/self/setgroups", "deny")) {
		perror("setgroups");
		return 1;
	}
	snprintf(map, sizeof(map), "%d %d 1", gid, gid);
	if (write_file("/proc/self/gid_map", map)) {
		perror("gid_map");
		return 1;
	}
	if (mount("none", "/", NULL, MS_REC | MS_PRIVATE, NULL)) {
		perror("mount --make-rprivate");
		return 1;
	}
	if (mount(new_socket_path, wl_socket, NULL, MS_BIND, NULL)) {
		perror("bind mount");
		return 1;
	}

	execvp(argv[0], argv);
	fprintf(stderr, "exec %s: %s\n", argv[0], strerror(errno));
	return 127;
}

static void usage(FILE *out, const char *name) {
	fprintf(out,
		"usage: %s [options] PROGRAM [ARGS...]   run PROGRAM with a restricted socket\n"
		"       %s [options] -s PATH             create a restricted socket at PATH\n"
		"options:\n"
		"  -s, --socket PATH       listener mode (keeps running until SIGINT/SIGTERM)\n"
		"  -e, --engine NAME       sandbox engine (default: wl-security-context)\n"
		"  -a, --app-id ID         app id (default: PROGRAM's basename, or none)\n"
		"  -i, --instance-id ID    instance id\n"
		"  -h, --help\n", name, name);
}

int main(int argc, char **argv) {
	static const struct option long_opts[] = {
		{ "socket",      required_argument, NULL, 's' },
		{ "engine",      required_argument, NULL, 'e' },
		{ "app-id",      required_argument, NULL, 'a' },
		{ "instance-id", required_argument, NULL, 'i' },
		{ "help",        no_argument,       NULL, 'h' },
		{ NULL, 0, NULL, 0 },
	};
	struct options opt = { .engine = "wl-security-context" };
	int c, ret;

	/* '+' : stop at the first non-option, so PROGRAM's own flags pass through. */
	while ((c = getopt_long(argc, argv, "+s:e:a:i:h", long_opts, NULL)) != -1) {
		switch (c) {
		case 's': opt.socket = optarg; break;
		case 'e': opt.engine = optarg; break;
		case 'a': opt.app_id = optarg; break;
		case 'i': opt.instance_id = optarg; break;
		case 'h': usage(stdout, argv[0]); return 0;
		default:  usage(stderr, argv[0]); return 1;
		}
	}
	argv += optind;
	argc -= optind;

	if ((opt.socket != NULL) == (argc > 0)) {
		usage(stderr, "wl-security-context");
		return 1;
	}

	char *wl_socket = get_wl_socket();
	if (!wl_socket) {
		fprintf(stderr, "Cannot find the Wayland socket (set WAYLAND_DISPLAY / XDG_RUNTIME_DIR)\n");
		return 1;
	}

	if (opt.socket) {
		ret = run_listener(wl_socket, &opt);
	} else {
		if (!opt.app_id) {
			const char *slash = strrchr(argv[0], '/');
			opt.app_id = slash ? slash + 1 : argv[0];
		}
		ret = run_wrapped(wl_socket, &opt, argv);
	}
	free(wl_socket);
	return ret;
}
