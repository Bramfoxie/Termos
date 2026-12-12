/* Asks for a password and a verification code in one PAM conversation,
 * so sshd sends both as one keyboard-interactive request. The expected
 * values come from the module arguments password= and code=. */
#include <security/pam_appl.h>
#include <security/pam_modules.h>
#include <stdlib.h>
#include <string.h>

static const char *argument(int argc, const char **argv, const char *name) {
    size_t length = strlen(name);
    for (int i = 0; i < argc; i++) {
        if (strncmp(argv[i], name, length) == 0) return argv[i] + length;
    }
    return NULL;
}

PAM_EXTERN int pam_sm_authenticate(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)flags;
    const char *password = argument(argc, argv, "password=");
    const char *code = argument(argc, argv, "code=");
    const struct pam_conv *conv = NULL;
    if (!password || !code) return PAM_AUTH_ERR;
    if (pam_get_item(pamh, PAM_CONV, (const void **)&conv) != PAM_SUCCESS || !conv || !conv->conv)
        return PAM_AUTH_ERR;
    struct pam_message first = {PAM_PROMPT_ECHO_OFF, "Password: "};
    struct pam_message second = {PAM_PROMPT_ECHO_ON, "Verification code: "};
    const struct pam_message *messages[2] = {&first, &second};
    struct pam_response *replies = NULL;
    if (conv->conv(2, messages, &replies, conv->appdata_ptr) != PAM_SUCCESS || !replies)
        return PAM_AUTH_ERR;
    int ok = replies[0].resp && replies[1].resp && strcmp(replies[0].resp, password) == 0 &&
        strcmp(replies[1].resp, code) == 0;
    for (int i = 0; i < 2; i++) {
        if (replies[i].resp) {
            memset(replies[i].resp, 0, strlen(replies[i].resp));
            free(replies[i].resp);
        }
    }
    free(replies);
    return ok ? PAM_SUCCESS : PAM_AUTH_ERR;
}

PAM_EXTERN int pam_sm_setcred(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}
