/*
 * libbionicfix - the one thing device ART cannot do off a device.
 *
 * libnativeloader.so preloads the entries of /system/etc/public.libraries.txt
 * through OpenSystemLibrary(), which lives in libnativebridge.so and only works
 * when the bionic linker exported a namespace:
 *
 *   android_namespace_t* ns = android_get_exported_namespace("system");
 *   if (ns == nullptr) ns = android_get_exported_namespace("default");
 *   LOG_ALWAYS_FATAL_IF(ns == nullptr, "Failed to get system namespace ...");
 *
 * The linker builds namespaces from an ld.config.txt at
 * /linkerconfig/ld.config.txt, a path compiled into the linker with no
 * environment override, which cannot exist on a normal desktop. On a device
 * that call always succeeds; off a device it always aborts.
 *
 * The same function already has a non-Android branch that does exactly what an
 * AppImage needs -- a plain dlopen in the default namespace:
 *
 *   #else
 *     return dlopen(path, flags);
 *
 * OpenSystemLibrary is extern "C" and LibraryNamespaces::Initialize calls it
 * across a DSO boundary, so a preloaded object defining the same symbol is
 * found first and the abort is never reached. That is the whole fix: no
 * namespace, no container, no chroot, no patched ART.
 *
 * Built freestanding (-nostdlib) so it needs no libc at build time and no
 * matching sysroot; its only outside symbol is dlopen, resolved by the bionic
 * libdl.so at load time.
 */

extern void *dlopen(const char *filename, int flags);

__attribute__((visibility("default"), used))
void *OpenSystemLibrary(const char *path, int flags) {
	/* RTLD_NOW, RTLD_LAZY, RTLD_NODELETE all pass straight through */
	return dlopen(path, flags);
}

/*
 * A second interposition, for the same reason: device ART sends every log line
 * to /dev/socket/logdw, which does not exist on a desktop and which an ordinary
 * user cannot create. Mirroring WARN and above to stderr means a user's bug
 * report has ART's own explanation in it instead of a bare SIGABRT.
 *
 * __android_log_write is non-variadic (LOG(ERROR) << ... in libbase ends up
 * here), so this needs no formatter and therefore no libc.
 */
extern long write(int fd, const void *buf, unsigned long count);

static unsigned long bf_strlen(const char *s) {
	unsigned long n = 0;
	while (s[n]) n++;
	return n;
}

__attribute__((visibility("default"), used))
int __android_log_write(int prio, const char *tag, const char *text) {
	/* ANDROID_LOG_WARN is 5; ignore VERBOSE/DEBUG/INFO to keep output usable */
	if (prio < 5 || tag == 0 || text == 0) return 0;
	write(2, tag, bf_strlen(tag));
	write(2, ": ", 2);
	write(2, text, bf_strlen(text));
	write(2, "\n", 1);
	return 1;
}
