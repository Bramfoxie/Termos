#ifndef CTERMOS_ROUTE_AUTH_H
#define CTERMOS_ROUTE_AUTH_H

#include <stdint.h>

/// Asks the system for administrator rights with its own dialog and starts `toolPath` as root
/// through AuthorizationExecuteWithPrivileges. The tool's standard input and output are one end
/// of a socket pair; `*outDescriptor` receives the other end, marked close-on-exec.
///
/// `prompt` is shown in the dialog; `iconPath` may be NULL. The rights are destroyed before the
/// call returns, so no authorization outlives it. Blocks until the user answers the dialog.
/// Returns errAuthorizationSuccess (0), errAuthorizationCanceled (-60006) when the user cancelled,
/// or another OSStatus.
int32_t termos_route_launch_privileged(const char *toolPath, const char *prompt, const char *iconPath, int32_t *outDescriptor);

#endif
