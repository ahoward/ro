/* leak_md.c — ASan/LSan driver for the ro_md shim.
 * Renders many times (reusing the shim's single buffer), then frees it, so
 * LSan should report zero leaks. Build via `make leakcheck`. */
#include <stdio.h>

extern const char *ro_md_to_html(const char *, unsigned long);
extern void        ro_md_free(void);

int main(void) {
  const char *md = "# H\n\n**bold** and `code`\n\n- x\n- y\n";
  for (int i = 0; i < 100; i++) (void)ro_md_to_html(md, 33);
  ro_md_free();  /* reclaim the reused buffer */
  printf("md leakcheck done\n");
  return 0;
}
