/* leak_yaml.c — ASan/LSan driver for the ro_yaml shim.
 * Runs many open/parse/close cycles, including nested map/seq skip paths,
 * to surface any per-cycle leak. Build via `make leakcheck`. */
#include <stdio.h>

extern void       *ro_yaml_open(const char *);
extern int         ro_yaml_next(void *);
extern const char *ro_yaml_scalar(void *);
extern void        ro_yaml_close(void *);

static void parse_all(const char *s) {
  void *h = ro_yaml_open(s);
  if (!h) return;
  int ev;
  while ((ev = ro_yaml_next(h)) > 0) {
    if (ev == 6) (void)ro_yaml_scalar(h);
  }
  ro_yaml_close(h);
}

int main(void) {
  const char *docs[3] = {
    "title: \"Q\"\ntags:\n  - a\n  - b\ndescription: hi\n",
    "a: 1\nb:\n  nested: x\n  deep:\n    - 1\n    - 2\n",  /* nested map+seq */
    "just: scalar\n"
  };
  for (int i = 0; i < 300; i++) parse_all(docs[i % 3]);
  printf("yaml leakcheck done\n");
  return 0;
}
