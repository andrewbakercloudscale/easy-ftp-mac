#ifndef CCURL_H
#define CCURL_H
#include <curl/curl.h>

/* curl_easy_setopt / getinfo are variadic, which Swift cannot call. */
static inline CURLcode ccurl_setopt_long(CURL *c, CURLoption o, long v) { return curl_easy_setopt(c, o, v); }
static inline CURLcode ccurl_setopt_off(CURL *c, CURLoption o, curl_off_t v) { return curl_easy_setopt(c, o, v); }
static inline CURLcode ccurl_setopt_ptr(CURL *c, CURLoption o, void *v) { return curl_easy_setopt(c, o, v); }
static inline CURLcode ccurl_setopt_str(CURL *c, CURLoption o, const char *v) { return curl_easy_setopt(c, o, v); }
typedef size_t (*ccurl_io_cb)(char *, size_t, size_t, void *);
typedef int (*ccurl_xfer_cb)(void *, curl_off_t, curl_off_t, curl_off_t, curl_off_t);
typedef int (*ccurl_debug_cb)(CURL *, curl_infotype, char *, size_t, void *);
static inline CURLcode ccurl_setopt_io(CURL *c, CURLoption o, ccurl_io_cb v) { return curl_easy_setopt(c, o, v); }
static inline CURLcode ccurl_setopt_xfer(CURL *c, ccurl_xfer_cb v) { return curl_easy_setopt(c, CURLOPT_XFERINFOFUNCTION, v); }
static inline CURLcode ccurl_setopt_debug(CURL *c, ccurl_debug_cb v) { return curl_easy_setopt(c, CURLOPT_DEBUGFUNCTION, v); }
static inline CURLcode ccurl_getinfo_long(CURL *c, CURLINFO i, long *v) { return curl_easy_getinfo(c, i, v); }
static inline CURLcode ccurl_getinfo_off(CURL *c, CURLINFO i, curl_off_t *v) { return curl_easy_getinfo(c, i, v); }
static inline CURLcode ccurl_getinfo_str(CURL *c, CURLINFO i, char **v) { return curl_easy_getinfo(c, i, v); }
/* CURLAUTH_* are unsigned-long shifts Swift does not import. */
static inline long ccurl_auth_basic(void) { return (long)CURLAUTH_BASIC; }
static inline long ccurl_auth_digest(void) { return (long)CURLAUTH_DIGEST; }
#endif
