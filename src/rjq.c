/*
 * rjq - a small shim that lets Raku's NativeCall drive libjq.
 *
 * libjq passes and returns its `jv` struct by value, which NativeCall cannot do,
 * so everything crossing this boundary is an int, a pointer or JSON text.
 *
 * libjq is dlopen()ed, and the few declarations needed are repeated here, so only
 * the libjq shared library (not its headers) is required. They match jq 1.6 - 1.8.
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
  unsigned char kind_flags;
  unsigned char pad_;
  unsigned short offset;
  int size;
  union { void *ptr; double number; } u;
} jv;

enum { KIND_INVALID = 0, KIND_NULL = 1, KIND_NUMBER = 4, KIND_STRING = 5, KIND_OBJECT = 7 };

typedef struct jq_state jq_state;
typedef struct jv_parser jv_parser;
typedef void (*msg_cb)(void *, jv);
typedef jv (*input_cb)(jq_state *, void *);

#define API(X) \
  X(jq_state *, jq_init, (void)) \
  X(void, jq_teardown, (jq_state **)) \
  X(void, jq_set_error_cb, (jq_state *, msg_cb, void *)) \
  X(void, jq_set_input_cb, (jq_state *, input_cb, void *)) \
  X(void, jq_set_debug_cb, (jq_state *, msg_cb, void *)) \
  X(void, jq_set_attr, (jq_state *, jv, jv)) \
  X(int, jq_compile_args, (jq_state *, const char *, jv)) \
  X(void, jq_start, (jq_state *, jv, int)) \
  X(jv, jq_next, (jq_state *)) \
  X(int, jq_halted, (jq_state *)) \
  X(jv, jq_get_exit_code, (jq_state *)) \
  X(jv, jq_get_error_message, (jq_state *)) \
  X(int, jv_get_kind, (jv)) \
  X(jv, jv_copy, (jv)) \
  X(void, jv_free, (jv)) \
  X(jv, jv_invalid, (void)) \
  X(jv, jv_invalid_with_msg, (jv)) \
  X(jv, jv_invalid_get_msg, (jv)) \
  X(int, jv_invalid_has_msg, (jv)) \
  X(jv, jv_null, (void)) \
  X(double, jv_number_value, (jv)) \
  X(jv, jv_array, (void)) \
  X(jv, jv_array_append, (jv, jv)) \
  X(jv, jv_string, (const char *)) \
  X(const char *, jv_string_value, (jv)) \
  X(jv, jv_parse_sized, (const char *, int)) \
  X(jv, jv_dump_string, (jv, int)) \
  X(jv_parser *, jv_parser_new, (int)) \
  X(void, jv_parser_set_buf, (jv_parser *, const char *, int, int)) \
  X(jv, jv_parser_next, (jv_parser *)) \
  X(void, jv_parser_free, (jv_parser *))

#define DECLARE(ret, name, args) static ret (*name) args;
API(DECLARE)
/* Only in jq 1.7+ */
static void (*jq_set_stderr_cb)(jq_state *, msg_cb, void *);

typedef struct {
  jq_state *jq;
  char *errors;       /* messages collected while compiling */
  int compiling;
  jv_parser *parser;  /* reads documents from `input` */
  char *input;        /* the parser does not copy its buffer, so we own it */
  int running;        /* a document is being processed */
  int wrapped;        /* the program expects [document, vars] */
  jv vars;
  jv text;            /* backs the string last returned by rjq_text */
  int exit_code;
} rjq;

/* What rjq_next() found. */
enum { END = 0, VALUE = 1, ERROR = 2, HALT_ERROR = 3, INPUT_ERROR = 4 };

/* Returns NULL on success, or else a description of the problem. */
const char *rjq_load(const char *path) {
  static char err[1024];
  static const char *names[] = {
    "libjq.so.1", "libjq.so", "libjq.1.dylib", "libjq.dylib",
    "/opt/homebrew/lib/libjq.dylib", "/usr/local/lib/libjq.dylib", NULL
  };
  static void *lib = NULL;
  if (lib) return NULL;

  void *h = NULL;
  if (path && *path) h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
  else for (int i = 0; names[i] && !h; i++) h = dlopen(names[i], RTLD_NOW | RTLD_LOCAL);
  if (!h) {
    const char *e = dlerror();
    snprintf(err, sizeof err, "%s", e ? e : "libjq not found");
    return err;
  }
#define RESOLVE(ret, name, args) \
  if (!(*(void **)&name = dlsym(h, #name))) { \
    snprintf(err, sizeof err, "this libjq has no %s()", #name); \
    dlclose(h); \
    return err; \
  }
  API(RESOLVE)
  *(void **)&jq_set_stderr_cb = dlsym(h, "jq_set_stderr_cb");
  lib = h;
  return NULL;
}

static void on_error(void *data, jv msg) {
  rjq *r = data;
  if (r->compiling && jv_get_kind(msg) == KIND_STRING) {
    const char *s = jv_string_value(msg);
    size_t old = r->errors ? strlen(r->errors) : 0;
    char *p = realloc(r->errors, old + strlen(s) + 2);
    if (p) {
      if (old) p[old++] = '\n';
      strcpy(p + old, s);
      r->errors = p;
    }
  }
  jv_free(msg);
}

/* `debug` and `stderr` behave as they do in the jq command. */
static void on_debug(void *data, jv msg) {
  (void)data;
  jv s = jv_dump_string(msg, 0);
  fprintf(stderr, "[\"DEBUG:\",%s]\n", jv_string_value(s));
  jv_free(s);
}

static void on_stderr(void *data, jv msg) {
  (void)data;
  jv s = jv_get_kind(msg) == KIND_STRING ? msg : jv_dump_string(msg, 0);
  fputs(jv_string_value(s), stderr);
  jv_free(s);
}

static jv next_document(rjq *r) {
  return r->parser ? jv_parser_next(r->parser) : jv_invalid();
}

/* Called for jq's `input` and `inputs`. */
static jv on_input(jq_state *jq, void *data) {
  (void)jq;
  return next_document(data);
}

rjq *rjq_new(void) {
  rjq *r = calloc(1, sizeof *r);
  if (!r) return NULL;
  r->jq = jq_init();
  if (!r->jq) { free(r); return NULL; }
  r->vars = jv_null();
  r->text = jv_null();
  jq_set_error_cb(r->jq, on_error, r);
  jq_set_input_cb(r->jq, on_input, r);
  jq_set_debug_cb(r->jq, on_debug, r);
  if (jq_set_stderr_cb) jq_set_stderr_cb(r->jq, on_stderr, r);
  return r;
}

static void drop_input(rjq *r) {
  if (r->parser) jv_parser_free(r->parser);
  free(r->input);
  r->parser = NULL;
  r->input = NULL;
  r->running = 0;
}

void rjq_free(rjq *r) {
  if (!r) return;
  drop_input(r);
  jv_free(r->vars);
  jv_free(r->text);
  jq_teardown(&r->jq);
  free(r->errors);
  free(r);
}

/* args and libs are JSON: an object of variables, and an array of directories.
   Returns true on success; see rjq_errors() otherwise. */
int rjq_compile(rjq *r, const char *program, const char *args, int args_len,
                const char *libs, int libs_len, int wrapped) {
  jv a = jv_parse_sized(args, args_len);
  if (jv_get_kind(a) != KIND_OBJECT) { jv_free(a); return 0; }
  jq_set_attr(r->jq, jv_string("JQ_LIBRARY_PATH"), jv_parse_sized(libs, libs_len));
  jq_set_attr(r->jq, jv_string("JQ_ORIGIN"), jv_string("."));
  jq_set_attr(r->jq, jv_string("PROGRAM_ORIGIN"), jv_string("."));
  r->wrapped = wrapped;
  r->compiling = 1;
  int ok = jq_compile_args(r->jq, program, a);
  r->compiling = 0;
  return ok;
}

const char *rjq_errors(rjq *r) { return r->errors ? r->errors : ""; }

/* Begin a run over the JSON document(s) in `json`. */
int rjq_start(rjq *r, const char *json, int len, const char *vars, int vars_len) {
  drop_input(r);
  r->input = malloc(len > 0 ? len : 1);
  if (!r->input) return 0;
  memcpy(r->input, json, len);
  jv_free(r->vars);
  r->vars = jv_parse_sized(vars, vars_len);
  r->parser = jv_parser_new(0);
  jv_parser_set_buf(r->parser, r->input, len, 0);
  return 1;
}

static void set_text(rjq *r, jv value) {
  jv_free(r->text);
  r->text = jv_dump_string(value, 0);
}

int rjq_next(rjq *r) {
  for (;;) {
    if (!r->running) {
      jv doc = next_document(r);
      if (jv_get_kind(doc) == KIND_INVALID) {
        int bad = jv_invalid_has_msg(jv_copy(doc));
        if (bad) set_text(r, jv_invalid_get_msg(doc));
        else jv_free(doc);
        drop_input(r);
        return bad ? INPUT_ERROR : END;
      }
      if (r->wrapped)
        doc = jv_array_append(jv_array_append(jv_array(), doc), jv_copy(r->vars));
      jq_start(r->jq, doc, 0);
      r->running = 1;
    }

    jv v = jq_next(r->jq);
    if (jv_get_kind(v) != KIND_INVALID) {
      set_text(r, v);
      return VALUE;
    }
    if (jq_halted(r->jq)) {
      jv_free(v);
      jv code = jq_get_exit_code(r->jq);
      jv msg = jq_get_error_message(r->jq);
      r->exit_code = jv_get_kind(code) == KIND_NUMBER ? (int)jv_number_value(code) : 0;
      jv_free(code);
      int quiet = jv_get_kind(msg) == KIND_INVALID && r->exit_code == 0;
      if (jv_get_kind(msg) == KIND_INVALID) { jv_free(msg); msg = jv_null(); }
      set_text(r, msg);
      drop_input(r);
      return quiet ? END : HALT_ERROR;
    }
    if (jv_invalid_has_msg(jv_copy(v))) {
      set_text(r, jv_invalid_get_msg(v));
      drop_input(r);
      return ERROR;
    }
    jv_free(v);
    r->running = 0;   /* on to the next document, if any */
  }
}

const char *rjq_text(rjq *r) { return jv_string_value(r->text); }
int rjq_exit_code(rjq *r) { return r->exit_code; }
