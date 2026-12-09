#include "CSSH2.h"
#include <string.h>
#include <stdlib.h>

static __thread const char *kbd_secret = NULL;

static void kbd_cb(const char *name, int name_len, const char *instruction, int instruction_len,
                   int num_prompts, const LIBSSH2_USERAUTH_KBDINT_PROMPT *prompts,
                   LIBSSH2_USERAUTH_KBDINT_RESPONSE *responses, void **abstract) {
    (void)name; (void)name_len; (void)instruction; (void)instruction_len; (void)prompts; (void)abstract;
    for (int i = 0; i < num_prompts; i++) {
        const char *s = kbd_secret ? kbd_secret : "";
        responses[i].text = strdup(s);
        responses[i].length = (unsigned int)strlen(s);
    }
}

int cssh2_userauth_kbdint(LIBSSH2_SESSION *s, const char *user, const char *secret) {
    kbd_secret = secret;
    int rc = libssh2_userauth_keyboard_interactive_ex(s, user, (unsigned int)strlen(user), kbd_cb);
    kbd_secret = NULL;
    return rc;
}
