/* ro_yaml.c — YAML parsing shim for spinel, over libyaml's event parser.
 *
 * libyaml is an event PULL parser (no parse-to-hash in the C API — that lives
 * in language bindings like Psych). Spinel FFI has no struct declarations and
 * :ptr can't enter Hashes/arrays, so we keep the parser + event structs in C,
 * owned by an opaque context, and expose a flat cursor:
 *
 *   ctx  = ro_yaml_open(src)     // opaque ctx* (NULL on init failure)
 *   ev   = ro_yaml_next(ctx)     // int event code (see RO_YAML_* below), <0 on error
 *   s    = ro_yaml_scalar(ctx)   // value of the last SCALAR event ("" otherwise)
 *          ro_yaml_close(ctx)
 *
 * The Ruby side rebuilds nested maps/seqs from the event stream. Scope is the
 * safe subset ro uses: block maps, seqs, plain scalars. We also report whether
 * a scalar was *plain* (unquoted) so Ruby can type-coerce int/bool/null only
 * for plain scalars (a quoted "true" stays a string, matching YAML semantics).
 */
#include <yaml.h>
#include <stdlib.h>
#include <string.h>

/* event codes returned by ro_yaml_next — stable contract with the Ruby side */
#define RO_YAML_NONE      0
#define RO_YAML_STREAM_S  1
#define RO_YAML_STREAM_E  2
#define RO_YAML_DOC_S     3
#define RO_YAML_DOC_E     4
#define RO_YAML_ALIAS     5
#define RO_YAML_SCALAR    6
#define RO_YAML_SEQ_S     7
#define RO_YAML_SEQ_E     8
#define RO_YAML_MAP_S     9
#define RO_YAML_MAP_E     10
#define RO_YAML_ERROR     (-1)

struct ctx {
  yaml_parser_t parser;
  yaml_event_t  event;
  int           have_event;   /* event currently holds a live event to delete */
  char         *input;        /* owned copy of source (libyaml keeps the ptr) */
  char          scalar[8192]; /* last scalar value, NUL-terminated */
  int           plain;        /* was the last scalar plain (unquoted)? */
};

void *ro_yaml_open(const char *src) {
  struct ctx *c = (struct ctx *)calloc(1, sizeof(struct ctx));
  if (!c) return NULL;
  if (!yaml_parser_initialize(&c->parser)) {
    free(c);
    return NULL;
  }
  /* libyaml keeps the input pointer (does not copy), and spinel strings are
   * call-duration only — so we own a copy in ctx and free it in close(). */
  size_t n = strlen(src);
  c->input = (char *)malloc(n + 1);
  if (!c->input) { yaml_parser_delete(&c->parser); free(c); return NULL; }
  memcpy(c->input, src, n + 1);
  yaml_parser_set_input_string(&c->parser, (const unsigned char *)c->input, n);
  c->scalar[0] = '\0';
  c->plain = 0;
  return c;
}

int ro_yaml_next(void *handle) {
  struct ctx *c = (struct ctx *)handle;
  if (!c) return RO_YAML_ERROR;

  if (c->have_event) {
    yaml_event_delete(&c->event);
    c->have_event = 0;
  }
  c->scalar[0] = '\0';
  c->plain = 0;

  if (!yaml_parser_parse(&c->parser, &c->event)) {
    return RO_YAML_ERROR;
  }
  c->have_event = 1;

  switch (c->event.type) {
    case YAML_STREAM_START_EVENT:   return RO_YAML_STREAM_S;
    case YAML_STREAM_END_EVENT:     return RO_YAML_STREAM_E;
    case YAML_DOCUMENT_START_EVENT: return RO_YAML_DOC_S;
    case YAML_DOCUMENT_END_EVENT:   return RO_YAML_DOC_E;
    case YAML_ALIAS_EVENT:          return RO_YAML_ALIAS;
    case YAML_SEQUENCE_START_EVENT: return RO_YAML_SEQ_S;
    case YAML_SEQUENCE_END_EVENT:   return RO_YAML_SEQ_E;
    case YAML_MAPPING_START_EVENT:  return RO_YAML_MAP_S;
    case YAML_MAPPING_END_EVENT:    return RO_YAML_MAP_E;
    case YAML_SCALAR_EVENT: {
      const char *v = (const char *)c->event.data.scalar.value;
      size_t len = c->event.data.scalar.length;
      if (len >= sizeof(c->scalar)) len = sizeof(c->scalar) - 1;
      memcpy(c->scalar, v, len);
      c->scalar[len] = '\0';
      /* plain_implicit != 0 means the scalar was written unquoted */
      c->plain = c->event.data.scalar.plain_implicit ? 1 : 0;
      return RO_YAML_SCALAR;
    }
    default:                        return RO_YAML_NONE;
  }
}

const char *ro_yaml_scalar(void *handle) {
  struct ctx *c = (struct ctx *)handle;
  if (!c) return "";
  return c->scalar;
}

int ro_yaml_scalar_plain(void *handle) {
  struct ctx *c = (struct ctx *)handle;
  if (!c) return 0;
  return c->plain;
}

void ro_yaml_close(void *handle) {
  struct ctx *c = (struct ctx *)handle;
  if (!c) return;
  if (c->have_event) yaml_event_delete(&c->event);
  yaml_parser_delete(&c->parser);
  free(c->input);
  free(c);
}
