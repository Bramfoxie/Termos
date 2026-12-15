#include "CTermosRouteAuth.h"

#include <Security/Authorization.h>
#include <Security/AuthorizationTags.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int32_t termos_route_launch_privileged(const char *toolPath, const char *prompt, const char *iconPath, int32_t *outDescriptor) {
    if (toolPath == NULL || outDescriptor == NULL) return errAuthorizationInvalidPointer;
    *outDescriptor = -1;

    AuthorizationRef authorization = NULL;
    OSStatus status = AuthorizationCreate(NULL, kAuthorizationEmptyEnvironment, kAuthorizationFlagDefaults, &authorization);
    if (status != errAuthorizationSuccess) return status;

    AuthorizationItem right = {kAuthorizationRightExecute, strlen(toolPath), (void *)toolPath, 0};
    AuthorizationRights rights = {1, &right};
    AuthorizationItem environmentItems[2];
    UInt32 environmentCount = 0;
    if (prompt != NULL) {
        environmentItems[environmentCount++] = (AuthorizationItem){kAuthorizationEnvironmentPrompt, strlen(prompt), (void *)prompt, 0};
    }
    if (iconPath != NULL) {
        environmentItems[environmentCount++] = (AuthorizationItem){kAuthorizationEnvironmentIcon, strlen(iconPath), (void *)iconPath, 0};
    }
    AuthorizationEnvironment environment = {environmentCount, environmentItems};
    AuthorizationFlags flags = kAuthorizationFlagDefaults | kAuthorizationFlagInteractionAllowed |
        kAuthorizationFlagPreAuthorize | kAuthorizationFlagExtendRights;
    status = AuthorizationCopyRights(authorization, &rights, &environment, flags, NULL);
    if (status != errAuthorizationSuccess) {
        AuthorizationFree(authorization, kAuthorizationFlagDestroyRights);
        return status;
    }

    char *arguments[] = {"--serve", NULL};
    FILE *pipe = NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    // The only public way to start a root process that inherits a private socket from the app,
    // without installing anything into the system.
    status = AuthorizationExecuteWithPrivileges(authorization, toolPath, kAuthorizationFlagDefaults, arguments, &pipe);
#pragma clang diagnostic pop
    AuthorizationFree(authorization, kAuthorizationFlagDestroyRights);
    if (status != errAuthorizationSuccess) {
        if (pipe != NULL) fclose(pipe);
        return status;
    }
    if (pipe == NULL) return errAuthorizationToolExecuteFailure;

    // Later children of the app must not inherit this end, or the helper would not see the
    // app exit while such a child lives.
    int descriptor = fcntl(fileno(pipe), F_DUPFD_CLOEXEC, 3);
    fclose(pipe);
    if (descriptor < 0) return errAuthorizationInternal;
    *outDescriptor = descriptor;
    return errAuthorizationSuccess;
}
