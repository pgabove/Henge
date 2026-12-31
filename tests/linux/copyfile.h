/* host/share.c on Linux, for its tests only: the WebDAV COPY that needs this isn't tested there. */
#define COPYFILE_ALL 0
#define COPYFILE_RECURSIVE 0
static inline int copyfile(const char *from, const char *to, void *state, int flags) { (void)from, (void)to, (void)state, (void)flags; return -1; }
