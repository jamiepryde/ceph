/*
 * libcephfs helper for test-pool-migration-wrong-pool.sh
 *
 * Usage: test-wrongpool-cephfs <conf> <fs_name> <cmd> [args...]
 *   mkdir <path>
 *   setxattr <path> <name> <value>     prints "rc=<n>"
 *   getxattr <path> <name>             prints "rc=<n> value=<v>"
 *   open_layout <path> <pool>          ceph_open_layout(O_CREAT); "rc=<n>"
 *   write <path> <bytes>               create, write, fsync; "write=<n> fsync=<n>"
 *   info <path>                        file pool name, replication, the OSDs
 *                                      of the first extent
 *   statfs                             "blocks=<kb> bfree=<kb> used_kb=<kb>"
 *
 * Build: gcc -D_FILE_OFFSET_BITS=64 -o test-wrongpool-cephfs test-wrongpool-cephfs.c
 *            -L<build>/lib -lcephfs
 */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/statvfs.h>
#include <sys/types.h>

/* the libcephfs calls used here (libcephfs.h needs C++ headers) */
struct ceph_mount_info;
int ceph_create(struct ceph_mount_info **cmount, const char * const id);
int ceph_conf_read_file(struct ceph_mount_info *cmount, const char *path_list);
int ceph_conf_set(struct ceph_mount_info *cmount, const char *option, const char *value);
int ceph_mount(struct ceph_mount_info *cmount, const char *root);
int ceph_unmount(struct ceph_mount_info *cmount);
int ceph_release(struct ceph_mount_info *cmount);
int ceph_mkdirs(struct ceph_mount_info *cmount, const char *path, mode_t mode);
int ceph_setxattr(struct ceph_mount_info *cmount, const char *path, const char *name,
                  const void *value, size_t size, int flags);
int ceph_getxattr(struct ceph_mount_info *cmount, const char *path, const char *name,
                  void *value, size_t size);
int ceph_open(struct ceph_mount_info *cmount, const char *path, int flags, mode_t mode);
int ceph_open_layout(struct ceph_mount_info *cmount, const char *path, int flags,
                     mode_t mode, int stripe_unit, int stripe_count, int object_size,
                     const char *data_pool);
int ceph_close(struct ceph_mount_info *cmount, int fd);
int ceph_write(struct ceph_mount_info *cmount, int fd, const char *buf, int64_t size,
               int64_t offset);
int ceph_fsync(struct ceph_mount_info *cmount, int fd, int syncdataonly);
int ceph_get_file_pool_name(struct ceph_mount_info *cmount, int fh, char *buf, size_t buflen);
int ceph_get_file_replication(struct ceph_mount_info *cmount, int fh);
int ceph_get_file_extent_osds(struct ceph_mount_info *cmount, int fd, int64_t offset,
                              int64_t *length, int *osds, int nosds);
int ceph_statfs(struct ceph_mount_info *cmount, const char *path, struct statvfs *stbuf);

static struct ceph_mount_info *cm;

static int do_mount(const char *conf, const char *fs)
{
  int r = ceph_create(&cm, "admin");
  if (r < 0) { fprintf(stderr, "ceph_create %d\n", r); return r; }
  r = ceph_conf_read_file(cm, conf);
  if (r < 0) { fprintf(stderr, "conf %d\n", r); return r; }
  ceph_conf_set(cm, "client_fs", fs);
  r = ceph_mount(cm, "/");
  if (r < 0) fprintf(stderr, "ceph_mount %d\n", r);
  return r;
}

int main(int argc, char **argv)
{
  if (argc < 4) {
    fprintf(stderr, "usage: %s <conf> <fs> <cmd> [args]\n", argv[0]);
    return 2;
  }
  const char *cmd = argv[3];
  if (do_mount(argv[1], argv[2]) < 0)
    return 1;
  int r = 0;
  if (!strcmp(cmd, "mkdir") && argc > 4) {
    r = ceph_mkdirs(cm, argv[4], 0755);
    printf("rc=%d\n", r == -EEXIST ? 0 : r);
  } else if (!strcmp(cmd, "setxattr") && argc > 6) {
    r = ceph_setxattr(cm, argv[4], argv[5], argv[6], strlen(argv[6]), 0);
    printf("rc=%d\n", r);
  } else if (!strcmp(cmd, "getxattr") && argc > 5) {
    char buf[4096];
    r = ceph_getxattr(cm, argv[4], argv[5], buf, sizeof(buf) - 1);
    if (r >= 0) buf[r] = 0; else buf[0] = 0;
    printf("rc=%d value=%s\n", r < 0 ? r : 0, buf);
  } else if (!strcmp(cmd, "open_layout") && argc > 5) {
    r = ceph_open_layout(cm, argv[4], O_CREAT | O_WRONLY, 0644, 0, 0, 0,
                         argv[5]);
    printf("rc=%d\n", r < 0 ? r : 0);
    if (r >= 0) ceph_close(cm, r);
  } else if (!strcmp(cmd, "write") && argc > 5) {
    int fd = ceph_open(cm, argv[4], O_CREAT | O_WRONLY | O_TRUNC, 0644);
    if (fd < 0) { printf("open=%d\n", fd); return 0; }
    size_t n = strtoul(argv[5], NULL, 0);
    char *b = (char *)malloc(n);
    memset(b, 'x', n);
    int w = ceph_write(cm, fd, b, n, 0);
    printf("write=%d\n", w);
    fflush(stdout);
    int f = ceph_fsync(cm, fd, 0);
    printf("fsync=%d\n", f);
    fflush(stdout);
    ceph_close(cm, fd);
    free(b);
  } else if (!strcmp(cmd, "info") && argc > 4) {
    int fd = ceph_open(cm, argv[4], O_RDONLY, 0);
    if (fd < 0) { printf("open=%d\n", fd); return 0; }
    char pname[256] = "";
    int pr = ceph_get_file_pool_name(cm, fd, pname, sizeof(pname));
    printf("file_pool_name=%s (rc %d)\n", pr >= 0 ? pname : "", pr < 0 ? pr : 0);
    printf("file_replication=%d\n", ceph_get_file_replication(cm, fd));
    int64_t len = 0;
    int osds[16];
    int no = ceph_get_file_extent_osds(cm, fd, 0, &len, osds, 16);
    printf("extent_osds=");
    for (int i = 0; i < no; i++) printf("%s%d", i ? "," : "", osds[i]);
    printf("\n");
    ceph_close(cm, fd);
  } else if (!strcmp(cmd, "statfs")) {
    struct statvfs st;
    r = ceph_statfs(cm, "/", &st);
    unsigned long long bs = st.f_frsize ? st.f_frsize : st.f_bsize;
    printf("rc=%d blocks_kb=%llu bfree_kb=%llu used_kb=%llu\n", r,
           (unsigned long long)st.f_blocks * bs / 1024,
           (unsigned long long)st.f_bfree * bs / 1024,
           (unsigned long long)(st.f_blocks - st.f_bfree) * bs / 1024);
  } else {
    fprintf(stderr, "bad command\n");
    r = 2;
  }
  ceph_unmount(cm);
  ceph_release(cm);
  return 0;
}
