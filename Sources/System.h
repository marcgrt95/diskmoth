#include <libproc.h>
#include <fcntl.h>
#include <sys/attr.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <string.h>
#include <unistd.h>

static inline int read_process_usage(pid_t pid, struct rusage_info_v2 *usage) {
    return proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)usage);
}

// Working directory of a process. Returns 0 on success.
static inline int process_cwd(pid_t pid, char *buffer, size_t size) {
    struct proc_vnodepathinfo info;
    if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, sizeof(info)) <= 0) return -1;
    strlcpy(buffer, info.pvi_cdir.vip_path, size);
    return 0;
}

// Don't follow links in any component, or trigger cloud hydration.
static inline int local_data(const struct stat *info) {
    return (info->st_flags & SF_DATALESS) == 0;
}
static inline int open_local_file(const char *path) {
    return open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK);
}

// Bytes APFS would free right away if this file were deleted. Blocks shared with
// clones or held by snapshots are left out. Returns -1 when the volume cannot tell.
static inline long long private_size(const char *path) {
    struct attrlist list;
    memset(&list, 0, sizeof(list));
    list.bitmapcount = ATTR_BIT_MAP_COUNT;
    list.forkattr = ATTR_CMNEXT_PRIVATESIZE;
    struct { u_int32_t length; off_t size; } __attribute__((aligned(4), packed)) result;
    if (getattrlist(path, &list, &result, sizeof(result), FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED) != 0) return -1;
    return result.size;
}

#include <errno.h>
#include <sys/clonefile.h>
#include <sys/xattr.h>
#include <sys/acl.h>
#include <sys/mount.h>
#include <sys/time.h>
#include <stdio.h>

#include <uuid/uuid.h>
static inline int sp_uuid(int fd, char *out) {
    struct statfs fs;
    if (fstatfs(fd,&fs) || !(fs.f_flags & MNT_LOCAL)) return 0;
    struct attrlist attrs = {0};
    attrs.bitmapcount = ATTR_BIT_MAP_COUNT;
    attrs.volattr = ATTR_VOL_INFO | ATTR_VOL_UUID;
    struct { uint32_t size; uuid_t uuid; } data = {0};
    if (getattrlist(fs.f_mntonname,&attrs,&data,sizeof(data),0) || data.size!=sizeof(data) || uuid_is_null(data.uuid)) return 0;
    uuid_unparse_lower(data.uuid,out);
    return 1;
}
static inline int sp_apfs(int fd) {
    struct statfs fs;
    if (fstatfs(fd, &fs) || strcmp(fs.f_fstypename, "apfs") || !(fs.f_flags & MNT_LOCAL)) return 0;
    struct attrlist attrs = {0};
    attrs.bitmapcount = ATTR_BIT_MAP_COUNT;
    attrs.volattr = ATTR_VOL_INFO | ATTR_VOL_CAPABILITIES;
    struct { uint32_t length; vol_capabilities_attr_t caps; } data = {0};
    if (getattrlist(fs.f_mntonname, &attrs, &data, sizeof(data), 0)) return 0;
    unsigned int mask = VOL_CAP_INT_CLONE | VOL_CAP_INT_RENAME_SWAP;
    return (data.caps.valid[VOL_CAPABILITIES_INTERFACES] &
            data.caps.capabilities[VOL_CAPABILITIES_INTERFACES] & mask) == mask;
}
// macOS writes com.apple.provenance itself. Any other attribute, a resource fork
// or a quarantine mark keeps the file out.
static inline int sp_no_attributes(int fd) {
    static const char known[] = "com.apple.provenance";
    char names[sizeof(known)];
    ssize_t length = flistxattr(fd,NULL,0,0);
    if (length == 0) return 1;
    return length == sizeof(known) && flistxattr(fd,names,sizeof(names),0) == sizeof(known) &&
        !memcmp(names,known,sizeof(known));
}
static inline int sp_no_acl(int fd) {
    acl_t acl = acl_get_fd_np(fd,ACL_TYPE_EXTENDED);
    if (!acl) return errno==ENOENT;
    acl_entry_t entry;
    int empty = acl_get_entry(acl, ACL_FIRST_ENTRY, &entry) != 0;
    acl_free(acl);
    return empty;
}
// Own, private to one name, no flags, no execution, no foreign writers, fully allocated.
static inline int sp_plain(int fd) {
    struct stat s;
    return !fstat(fd,&s) && S_ISREG(s.st_mode) && s.st_uid == getuid() && s.st_nlink == 1 &&
        !s.st_flags && !(s.st_mode & 07133) && s.st_size > 0 && s.st_blocks >= (s.st_size+511)/512 &&
        sp_no_attributes(fd) && sp_no_acl(fd);
}
// Give a private staged clone the visible metadata of the file it will replace.
static inline int sp_adopt(int clone, const struct stat *target) {
    struct attrlist attrs = {0};
    attrs.bitmapcount = ATTR_BIT_MAP_COUNT;
    attrs.commonattr = ATTR_CMN_CRTIME;
    struct timespec born = target->st_birthtimespec;
    struct timespec times[2] = { target->st_atimespec, target->st_mtimespec };
    return fchown(clone,-1,target->st_gid) || fchmod(clone,target->st_mode & 07777) ||
        fsetattrlist(clone,&attrs,&born,sizeof(born),0) || futimens(clone,times);
}
// The staged file lives outside the project. A project folder never holds a second name.
static inline int sp_exchange(int stage, const char *name, int dir, const char *target) {
    return renameatx_np(stage,name,dir,target,RENAME_SWAP);
}
// Puts a file back only while its name is still free.
static inline int sp_restore(int stage, const char *name, int dir, const char *target) {
    return renameatx_np(stage,name,dir,target,RENAME_EXCL);
}
static inline int sp_clone(int src, int dir, const char *name) {
    return fclonefileat(src,dir,name,CLONE_NOOWNERCOPY);
}

// Write generation and access rules of one name. APFS raises the generation with every write,
// even when a program restores the dates afterwards. It survives a rename, unlike the change
// time. Zero means that a process has the file mapped for writing right now.
static inline int sp_trait(int dir, const char *name, uint32_t *generation, uint32_t *rules) {
    struct attrlist attrs = {0};
    attrs.bitmapcount = ATTR_BIT_MAP_COUNT;
    attrs.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_GEN_COUNT | ATTR_CMN_EXTENDED_SECURITY;
    struct { uint32_t length; attribute_set_t got; char rest[8192]; } __attribute__((aligned(4), packed)) data;
    if (getattrlistat(dir, name, &attrs, &data, sizeof(data), FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED)) return -1;
    if (!(data.got.commonattr & ATTR_CMN_GEN_COUNT)) return -1;
    memcpy(generation, data.rest, 4);
    *rules = 0;
    if (data.got.commonattr & ATTR_CMN_EXTENDED_SECURITY) {
        attrreference_t ref;
        memcpy(&ref, data.rest + 4, sizeof(ref));
        // magic, owner and group come before the number of entries.
        size_t at = 4 + (size_t)ref.attr_dataoffset + 36;
        if (ref.attr_length >= 44) {
            if (at + 4 > sizeof(data.rest)) return -1;
            memcpy(rules, data.rest + at, 4);
            if (*rules == UINT32_MAX) *rules = 0;
        }
    }
    return 0;
}
// Looking never changes an access date and never fetches a file from the cloud. For this thread only.
static inline int sp_quiet_reads(void) {
    return setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD, IOPOL_ATIME_UPDATES_OFF) |
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF);
}

// CRC-32 as used by ZIP. The processor computes it where it can.
#if defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
static inline uint32_t sp_crc(uint32_t crc, const void *data, size_t length) {
    const unsigned char *p = data;
    crc = ~crc;
    for (; length >= 8; length -= 8, p += 8) { uint64_t v; memcpy(&v, p, 8); crc = __crc32d(crc, v); }
    for (; length > 0; length--, p++) crc = __crc32b(crc, *p);
    return ~crc;
}
#else
static inline uint32_t sp_crc(uint32_t crc, const void *data, size_t length) {
    const unsigned char *p = data;
    crc = ~crc;
    for (; length > 0; length--, p++) {
        crc ^= *p;
        for (int bit = 0; bit < 8; bit++) crc = crc >> 1 ^ (0xEDB88320u & (0u - (crc & 1u)));
    }
    return ~crc;
}
#endif

// How APFS stores one file: bytes nobody else uses, the clone family and how many files
// still share everything. A clone that was written to gets its own family and a count of one,
// although it may keep almost every block of the others alive.
struct sp_blocks { long long own; unsigned long long family; unsigned int members; int shares; };
static inline int sp_blocks_at(int dir, const char *name, struct sp_blocks *out) {
    struct attrlist attrs = {0};
    attrs.bitmapcount = ATTR_BIT_MAP_COUNT;
    attrs.commonattr = ATTR_CMN_RETURNED_ATTRS;
    attrs.forkattr = ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT;
    struct { uint32_t length; attribute_set_t got; off_t own; uint64_t family; uint64_t flags; uint32_t members; }
        __attribute__((aligned(4), packed)) data;
    if (getattrlistat(dir, name, &attrs, &data, sizeof(data), FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED)) return -1;
    if ((data.got.forkattr & attrs.forkattr) != attrs.forkattr) return -1;
    out->own = data.own; out->family = data.family; out->members = data.members;
    out->shares = (data.flags & EF_MAY_SHARE_BLOCKS) != 0;
    return 0;
}
// When an item was created and when it came to its folder. A copy can carry the first date of its original.
static inline int sp_arrival(const char *path, long *born, long *added) {
    struct attrlist attrs = {0};
    attrs.bitmapcount = ATTR_BIT_MAP_COUNT;
    attrs.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_CRTIME | ATTR_CMN_ADDEDTIME;
    struct { uint32_t length; attribute_set_t got; struct timespec born, added; } __attribute__((aligned(4), packed)) data;
    if (getattrlist(path, &attrs, &data, sizeof(data), FSOPT_NOFOLLOW)) return -1;
    if ((data.got.commonattr & attrs.commonattr) != attrs.commonattr) return -1;
    *born = data.born.tv_sec; *added = data.added.tv_sec;
    return 0;
}
// Physical place of the run that starts at `offset`. -1 as place means a hole.
static inline int sp_extent(int fd, off_t offset, off_t left, off_t *place, off_t *length) {
    struct log2phys look = {0};
    look.l2p_contigbytes = left;
    look.l2p_devoffset = offset;
    if (fcntl(fd, F_LOG2PHYS_EXT, &look) != 0 || look.l2p_contigbytes <= 0) return -1;
    *place = look.l2p_devoffset; *length = look.l2p_contigbytes;
    return 0;
}
// Everything written so far on this volume is on the medium afterwards.
static inline int sp_flush(int fd) {
    return fsync_volume_np(fd, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT);
}

// Read TCP state only for selected server processes. Bound the number of
// descriptors and socket lookups. A partial lookup cannot rule out a listener.
static inline int sp_tcp_listener(pid_t pid, uint64_t started) {
    struct proc_fdinfo fds[256];
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, sizeof(fds));
    if (bytes <= 0 || bytes > (int)sizeof(fds)) return -1;
    int count = bytes / (int)sizeof(fds[0]);
    int result = bytes == sizeof(fds) ? -1 : 0;
    int checked = 0;
    for (int i = 0; i < count; ++i) {
        if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
        if (++checked > 24) return -1;
        struct socket_fdinfo info;
        if (proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &info, sizeof(info)) != sizeof(info)) {
            result = -1;
            continue;
        }
        if (info.psi.soi_kind == SOCKINFO_TCP && info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN) {
            result = 1;
            break;
        }
    }
    struct rusage_info_v2 usage;
    if (read_process_usage(pid, &usage) || usage.ri_proc_start_abstime != started) return -1;
    return result;
}
