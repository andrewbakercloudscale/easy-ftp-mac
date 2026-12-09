#ifndef CSSH2_H
#define CSSH2_H
#include <libssh2.h>
#include <libssh2_sftp.h>
#include <sys/socket.h>
#include <string.h>

/* libssh2 macros Swift cannot import. */
static inline int cssh2_session_handshake(LIBSSH2_SESSION *s, int sock) { return libssh2_session_handshake(s, sock); }
static inline LIBSSH2_SESSION *cssh2_session_init(void) { return libssh2_session_init_ex(NULL, NULL, NULL, NULL); }
static inline int cssh2_session_disconnect(LIBSSH2_SESSION *s, const char *d) { return libssh2_session_disconnect_ex(s, SSH_DISCONNECT_BY_APPLICATION, d, ""); }
static inline int cssh2_userauth_password(LIBSSH2_SESSION *s, const char *u, const char *p) { return libssh2_userauth_password_ex(s, u, (unsigned int)strlen(u), p, (unsigned int)strlen(p), NULL); }
static inline int cssh2_userauth_publickey_fromfile(LIBSSH2_SESSION *s, const char *u, const char *pub, const char *priv, const char *pass) { return libssh2_userauth_publickey_fromfile_ex(s, u, (unsigned int)strlen(u), pub, priv, pass); }
static inline LIBSSH2_SFTP_HANDLE *cssh2_sftp_open(LIBSSH2_SFTP *f, const char *path, unsigned long flags, long mode, int type) { return libssh2_sftp_open_ex(f, path, (unsigned int)strlen(path), flags, mode, type); }
static inline int cssh2_sftp_stat(LIBSSH2_SFTP *f, const char *path, LIBSSH2_SFTP_ATTRIBUTES *a) { return libssh2_sftp_stat_ex(f, path, (unsigned int)strlen(path), LIBSSH2_SFTP_STAT, a); }
static inline int cssh2_sftp_lstat(LIBSSH2_SFTP *f, const char *path, LIBSSH2_SFTP_ATTRIBUTES *a) { return libssh2_sftp_stat_ex(f, path, (unsigned int)strlen(path), LIBSSH2_SFTP_LSTAT, a); }
static inline int cssh2_sftp_setstat(LIBSSH2_SFTP *f, const char *path, LIBSSH2_SFTP_ATTRIBUTES *a) { return libssh2_sftp_stat_ex(f, path, (unsigned int)strlen(path), LIBSSH2_SFTP_SETSTAT, a); }
static inline int cssh2_sftp_mkdir(LIBSSH2_SFTP *f, const char *path, long mode) { return libssh2_sftp_mkdir_ex(f, path, (unsigned int)strlen(path), mode); }
static inline int cssh2_sftp_rmdir(LIBSSH2_SFTP *f, const char *path) { return libssh2_sftp_rmdir_ex(f, path, (unsigned int)strlen(path)); }
static inline int cssh2_sftp_unlink(LIBSSH2_SFTP *f, const char *path) { return libssh2_sftp_unlink_ex(f, path, (unsigned int)strlen(path)); }
static inline int cssh2_sftp_rename(LIBSSH2_SFTP *f, const char *a, const char *b, long flags) { return libssh2_sftp_rename_ex(f, a, (unsigned int)strlen(a), b, (unsigned int)strlen(b), flags); }
static inline int cssh2_sftp_realpath(LIBSSH2_SFTP *f, const char *path, char *out, unsigned int len) { return libssh2_sftp_symlink_ex(f, path, (unsigned int)strlen(path), out, len, LIBSSH2_SFTP_REALPATH); }
static inline int cssh2_sftp_close(LIBSSH2_SFTP_HANDLE *h) { return libssh2_sftp_close_handle(h); }
static inline LIBSSH2_CHANNEL *cssh2_channel_open_session(LIBSSH2_SESSION *s) { return libssh2_channel_open_ex(s, "session", sizeof("session") - 1, LIBSSH2_CHANNEL_WINDOW_DEFAULT, LIBSSH2_CHANNEL_PACKET_DEFAULT, NULL, 0); }
static inline int cssh2_channel_exec(LIBSSH2_CHANNEL *c, const char *cmd) { return libssh2_channel_process_startup(c, "exec", sizeof("exec") - 1, cmd, (unsigned int)strlen(cmd)); }
static inline ssize_t cssh2_channel_read(LIBSSH2_CHANNEL *c, char *buf, size_t n) { return libssh2_channel_read_ex(c, 0, buf, n); }
static inline ssize_t cssh2_channel_read_stderr(LIBSSH2_CHANNEL *c, char *buf, size_t n) { return libssh2_channel_read_ex(c, SSH_EXTENDED_DATA_STDERR, buf, n); }
static inline ssize_t cssh2_channel_write(LIBSSH2_CHANNEL *c, const char *buf, size_t n) { return libssh2_channel_write_ex(c, 0, buf, n); }
static inline int cssh2_attr_is_dir(unsigned long perm) { return LIBSSH2_SFTP_S_ISDIR(perm); }
static inline int cssh2_attr_is_link(unsigned long perm) { return LIBSSH2_SFTP_S_ISLNK(perm); }
static inline int cssh2_attr_is_reg(unsigned long perm) { return LIBSSH2_SFTP_S_ISREG(perm); }

/* keyboard-interactive: answers every prompt with the one secret the app holds for this
   attempt. The secret is set before the call and cleared after; prompts are never logged. */
int cssh2_userauth_kbdint(LIBSSH2_SESSION *s, const char *user, const char *secret);
#endif
