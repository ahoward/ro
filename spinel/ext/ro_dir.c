/* ro_dir.c — directory enumeration shim for spinel.
 *
 * Spinel's runtime has only Dir.pwd / Dir.home — no readdir. ro's whole
 * model is walking directories, so we expose a flat cursor over libc
 * opendir/readdir/closedir via FFI.
 *
 *   handle = ro_dir_open(path)   // opaque DIR* (NULL on failure)
 *   name   = ro_dir_next(handle) // entry name, or "" when exhausted
 *            ro_dir_close(handle)
 *
 * ro_dir_next returns a pointer into a static buffer, valid until the next
 * call — the Ruby side copies it (spinel :str return is copied into a GC
 * string at the call boundary).
 */
#include <dirent.h>
#include <string.h>

void *ro_dir_open(const char *path) {
  return (void *)opendir(path);
}

const char *ro_dir_next(void *handle) {
  static char namebuf[1024];
  if (handle == 0) return "";
  struct dirent *de = readdir((DIR *)handle);
  if (de == 0) return "";
  /* copy into our static buffer so the lifetime is well-defined */
  strncpy(namebuf, de->d_name, sizeof(namebuf) - 1);
  namebuf[sizeof(namebuf) - 1] = '\0';
  return namebuf;
}

void ro_dir_close(void *handle) {
  if (handle != 0) closedir((DIR *)handle);
}
