// Probe-only SQLite VFS. Count successful temporary writes even if the
// sorter unlinks the file before a process counter observes the flush.
#include <sqlite3.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <stdint.h>
typedef struct { sqlite3_io_methods methods; const sqlite3_io_methods *original; } Probe;
static sqlite3_vfs wrapper, *base;
static _Atomic uint64_t bytes;
uint64_t panel_bytes(void) { return atomic_load(&bytes); }
static int closeTemp(sqlite3_file *f) {
    Probe *p = (Probe *)f->pMethods;
    f->pMethods = p->original;
    free(p);
    return f->pMethods->xClose(f);
}
static int writeTemp(sqlite3_file *f, const void *buf, int n, sqlite3_int64 pos) {
    Probe *p = (Probe *)f->pMethods;
    int rc = p->original->xWrite(f,buf,n,pos);
    if (rc == SQLITE_OK) atomic_fetch_add(&bytes,n);
    return rc;
}
static int openFile(sqlite3_vfs *v, const char *path, sqlite3_file *f, int flags, int *out) {
    int rc = base->xOpen(base,path,f,flags,out);
    if (rc == SQLITE_OK && (!path || (flags & SQLITE_OPEN_DELETEONCLOSE))) {
        Probe *p = malloc(sizeof(*p));
        if (!p) abort();
        p->original = f->pMethods;
        p->methods = *p->original;
        p->methods.xWrite = writeTemp;
        p->methods.xClose = closeTemp;
        f->pMethods = &p->methods;
    }
    return rc;
}
int install_panel_probe(void) {
    base = sqlite3_vfs_find(NULL);
    if (!base) return -1;
    wrapper = *base;
    wrapper.zName = "panel-io";
    wrapper.pNext = NULL;
    wrapper.xOpen = openFile;
    return sqlite3_vfs_register(&wrapper,1);
}
