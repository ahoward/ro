/* ro_md.c — markdown→HTML shim for spinel, over md4c's md_html().
 *
 * Spinel FFI has no callbacks, but md_html() delivers output via a callback.
 * So we wrap it: accumulate the callback chunks and return a C string.
 *
 *   html = ro_md_to_html(markdown, len)   // valid until the next call
 *
 * Memory: a single process-owned buffer is grown as needed and REUSED across
 * calls — no per-call malloc, nothing leaks. Spinel copies the :str return
 * into a GC string at the FFI boundary, so the returned pointer only needs to
 * stay valid until the next ro_md_to_html() call. ro_md_free() releases the
 * buffer outright if a caller wants to reclaim it (e.g. a long-lived daemon).
 *
 * GitHub dialect (tables, strikethrough, tasklists, autolinks).
 */
#include <md4c-html.h>
#include <stdlib.h>
#include <string.h>

static char  *g_buf;   /* reused output buffer (process-owned) */
static size_t g_len;
static size_t g_cap;

static void sink(const MD_CHAR *data, MD_SIZE size, void *ud) {
  (void)ud;
  if (g_len + size + 1 > g_cap) {
    size_t nc = (g_len + size + 1) * 2;
    char  *np = (char *)realloc(g_buf, nc);
    if (!np) return;               /* drop on OOM rather than crash */
    g_buf = np;
    g_cap = nc;
  }
  memcpy(g_buf + g_len, data, size);
  g_len += size;
  g_buf[g_len] = '\0';
}

const char *ro_md_to_html(const char *input, size_t n) {
  if (g_cap == 0) {
    g_cap = 256;
    g_buf = (char *)malloc(g_cap);
    if (!g_buf) { g_cap = 0; return ""; }
  }
  g_len = 0;
  g_buf[0] = '\0';
  md_html(input, (MD_SIZE)n, sink, NULL, MD_DIALECT_GITHUB, 0);
  return g_buf;
}

/* Release the reused buffer. Optional — only useful for long-lived processes
 * that want the memory back; the next ro_md_to_html() re-allocates. */
void ro_md_free(void) {
  free(g_buf);
  g_buf = NULL;
  g_len = 0;
  g_cap = 0;
}
