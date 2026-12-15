#include "CTermosRouteTable.h"

#include <errno.h>
#include <stddef.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <netinet/in.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#define ROUNDUP(a) ((a) > 0 ? (1 + (((a) - 1) | (sizeof(uint32_t) - 1))) : sizeof(uint32_t))

static int mask_prefix(const struct sockaddr *mask, int32_t family) {
    if (mask == NULL) return family == AF_INET ? 32 : 128;
    const uint8_t *bytes;
    size_t length;
    size_t offset;
    if (family == AF_INET) {
        offset = offsetof(struct sockaddr_in, sin_addr);
        length = 4;
    } else {
        offset = offsetof(struct sockaddr_in6, sin6_addr);
        length = 16;
    }
    bytes = (const uint8_t *)mask + offset;
    // The kernel shortens masks to their last non-zero byte; missing bytes are zero.
    size_t available = mask->sa_len > offset ? mask->sa_len - offset : 0;
    int prefix = 0;
    for (size_t i = 0; i < length; i++) {
        uint8_t byte = i < available ? bytes[i] : 0;
        for (int bit = 7; bit >= 0; bit--) {
            if (byte & (1 << bit)) prefix++;
            else return prefix;
        }
    }
    return prefix;
}

static void fill_mask(int32_t family, int32_t prefix, struct sockaddr_storage *mask) {
    memset(mask, 0, sizeof(*mask));
    uint8_t *bytes;
    int length;
    if (family == AF_INET) {
        struct sockaddr_in *sin = (struct sockaddr_in *)mask;
        sin->sin_len = sizeof(*sin);
        sin->sin_family = AF_INET;
        bytes = (uint8_t *)&sin->sin_addr;
        length = 4;
    } else {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)mask;
        sin6->sin6_len = sizeof(*sin6);
        sin6->sin6_family = AF_INET6;
        bytes = (uint8_t *)&sin6->sin6_addr;
        length = 16;
    }
    for (int i = 0; i < length && prefix > 0; i++, prefix -= 8) {
        bytes[i] = prefix >= 8 ? 0xff : (uint8_t)(0xff << (8 - prefix));
    }
}

/// Copies the address of `sa` when it is of `family` and long enough to hold one. Returns 1 when
/// it copied, else 0. `sa` must be readable for `sa->sa_len` bytes.
static int read_address(const struct sockaddr *sa, int32_t family, uint8_t *out, uint32_t *scope) {
    if (family == AF_INET && sa->sa_family == AF_INET) {
        if (sa->sa_len < offsetof(struct sockaddr_in, sin_addr) + 4) return 0;
        memcpy(out, &((const struct sockaddr_in *)sa)->sin_addr, 4);
        return 1;
    }
    if (family == AF_INET6 && sa->sa_family == AF_INET6) {
        if (sa->sa_len < offsetof(struct sockaddr_in6, sin6_addr) + 16) return 0;
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)sa;
        memcpy(out, &sin6->sin6_addr, 16);
        if (scope && sa->sa_len >= sizeof(struct sockaddr_in6)) *scope = sin6->sin6_scope_id;
        // The kernel embeds the scope of link-local addresses in bytes 2 and 3 (KAME).
        if (out[0] == 0xfe && (out[1] & 0xc0) == 0x80) {
            uint32_t embedded = ((uint32_t)out[2] << 8) | out[3];
            if (scope && *scope == 0) *scope = embedded;
            out[2] = 0;
            out[3] = 0;
        }
        return 1;
    }
    return 0;
}

int troute_parse(const uint8_t *message, size_t length, int32_t family, troute_entry *entry) {
    if (message == NULL || entry == NULL || (family != AF_INET && family != AF_INET6)) return 0;
    if (length < sizeof(struct rt_msghdr)) return 0;
    struct rt_msghdr header;
    memcpy(&header, message, sizeof(header));
    if (header.rtm_msglen > length || header.rtm_msglen < sizeof(header)) return 0;
    memset(entry, 0, sizeof(*entry));
    int full = family == AF_INET ? 32 : 128;

    const uint8_t *end = message + header.rtm_msglen;
    const uint8_t *cursor = message + sizeof(header);
    const struct sockaddr *reported[RTAX_MAX];
    memset(reported, 0, sizeof(reported));
    for (int index = 0; index < RTAX_MAX; index++) {
        if (!(header.rtm_addrs & (1 << index))) continue;
        // Only sa_len is read before the step is checked; the kernel shortens masks below
        // sizeof(struct sockaddr).
        if (cursor + 2 > end) break;
        const struct sockaddr *sa = (const struct sockaddr *)cursor;
        size_t step = ROUNDUP(sa->sa_len);
        if (cursor + step > end) break;
        reported[index] = sa;
        cursor += step;
    }

    const struct sockaddr *rdst = reported[RTAX_DST];
    if (rdst == NULL || !read_address(rdst, family, entry->destination, NULL)) return 0;
    entry->family = family;
    entry->flags = header.rtm_flags;
    entry->prefix = (entry->flags & RTF_HOST) ? full : mask_prefix(reported[RTAX_NETMASK], family);
    entry->interfaceIndex = header.rtm_index;

    const struct sockaddr *gateway = reported[RTAX_GATEWAY];
    if (gateway != NULL) {
        if (gateway->sa_family == AF_LINK) {
            const struct sockaddr_dl *sdl = (const struct sockaddr_dl *)gateway;
            entry->gatewayKind = TROUTE_GATEWAY_LINK;
            if (gateway->sa_len >= offsetof(struct sockaddr_dl, sdl_type) && sdl->sdl_index != 0) {
                entry->interfaceIndex = sdl->sdl_index;
            }
        } else if (read_address(gateway, family, entry->gateway, &entry->gatewayScope)) {
            entry->gatewayKind = TROUTE_GATEWAY_ADDRESS;
        }
    }
    const struct sockaddr *interface = reported[RTAX_IFP];
    if (interface != NULL && interface->sa_family == AF_LINK && interface->sa_len >= offsetof(struct sockaddr_dl, sdl_data)) {
        const struct sockaddr_dl *sdl = (const struct sockaddr_dl *)interface;
        size_t room = interface->sa_len - offsetof(struct sockaddr_dl, sdl_data);
        size_t nameLength = sdl->sdl_nlen < room ? sdl->sdl_nlen : room;
        if (nameLength > sizeof(entry->interfaceName) - 1) nameLength = sizeof(entry->interfaceName) - 1;
        memcpy(entry->interfaceName, sdl->sdl_data, nameLength);
        entry->interfaceName[nameLength] = 0;
        if (sdl->sdl_index != 0) entry->interfaceIndex = sdl->sdl_index;
    }
    if (entry->interfaceName[0] == 0 && entry->interfaceIndex != 0) {
        if_indextoname(entry->interfaceIndex, entry->interfaceName);
    }
    return 1;
}

int troute_lookup(int32_t family, const uint8_t *address, int32_t prefix, troute_entry *entry, int32_t *found) {
    if ((family != AF_INET && family != AF_INET6) || address == NULL || entry == NULL || found == NULL) return EINVAL;
    int full = family == AF_INET ? 32 : 128;
    if (prefix > full) return EINVAL;
    memset(entry, 0, sizeof(*entry));
    *found = 0;

    struct {
        struct rt_msghdr header;
        uint8_t space[512];
    } message;
    memset(&message, 0, sizeof(message));

    uint8_t *cursor = message.space;
    struct sockaddr_storage destination;
    memset(&destination, 0, sizeof(destination));
    if (family == AF_INET) {
        struct sockaddr_in *sin = (struct sockaddr_in *)&destination;
        sin->sin_len = sizeof(*sin);
        sin->sin_family = AF_INET;
        memcpy(&sin->sin_addr, address, 4);
    } else {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)&destination;
        sin6->sin6_len = sizeof(*sin6);
        sin6->sin6_family = AF_INET6;
        memcpy(&sin6->sin6_addr, address, 16);
    }
    struct sockaddr *dst = (struct sockaddr *)&destination;
    memcpy(cursor, dst, dst->sa_len);
    cursor += ROUNDUP(dst->sa_len);
    int addrs = RTA_DST | RTA_IFP;

    // A host route has no mask; a best-match lookup of its address returns it when it exists.
    int exact_network = prefix >= 0 && prefix < full;
    if (exact_network) {
        struct sockaddr_storage mask;
        fill_mask(family, prefix, &mask);
        struct sockaddr *m = (struct sockaddr *)&mask;
        memcpy(cursor, m, m->sa_len);
        cursor += ROUNDUP(m->sa_len);
        addrs |= RTA_NETMASK;
    }

    struct sockaddr_dl ifp;
    memset(&ifp, 0, sizeof(ifp));
    ifp.sdl_len = sizeof(ifp);
    ifp.sdl_family = AF_LINK;
    memcpy(cursor, &ifp, sizeof(ifp));
    cursor += ROUNDUP(sizeof(ifp));

    static int32_t sequence = 0;
    int32_t seq = __sync_add_and_fetch(&sequence, 1);
    message.header.rtm_msglen = (u_short)(cursor - (uint8_t *)&message);
    message.header.rtm_version = RTM_VERSION;
    message.header.rtm_type = RTM_GET;
    message.header.rtm_flags = RTF_UP;
    message.header.rtm_addrs = addrs;
    message.header.rtm_seq = seq;

    int fd = socket(PF_ROUTE, SOCK_RAW, family);
    if (fd < 0) return errno;
    struct timeval timeout = {2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));

    if (write(fd, &message, message.header.rtm_msglen) < 0) {
        int error = errno;
        close(fd);
        return error == ESRCH ? 0 : error;
    }

    pid_t pid = getpid();
    ssize_t length = 0;
    for (int attempt = 0; attempt < 64; attempt++) {
        length = read(fd, &message, sizeof(message));
        if (length < 0) {
            int error = errno;
            close(fd);
            return error;
        }
        if (length >= (ssize_t)sizeof(struct rt_msghdr) && message.header.rtm_seq == seq &&
            message.header.rtm_pid == pid && message.header.rtm_type == RTM_GET) {
            break;
        }
        length = 0;
    }
    close(fd);
    if (length == 0) return ETIMEDOUT;
    if (message.header.rtm_errno != 0) return message.header.rtm_errno == ESRCH ? 0 : message.header.rtm_errno;
    if (message.header.rtm_msglen > length) return EMSGSIZE;
    if (!troute_parse((const uint8_t *)&message, (size_t)length, family, entry)) return 0;

    if (exact_network) {
        if (entry->prefix != prefix || memcmp(entry->destination, address, family == AF_INET ? 4 : 16) != 0) return 0;
    } else if (prefix == full) {
        if (!(entry->flags & RTF_HOST) || memcmp(entry->destination, address, family == AF_INET ? 4 : 16) != 0) return 0;
    }
    *found = 1;
    return 0;
}

int troute_dump(int32_t family, troute_entry *entries, int32_t capacity, int32_t *count) {
    if ((family != AF_INET && family != AF_INET6) || entries == NULL || count == NULL || capacity < 0) return EINVAL;
    *count = 0;
    int mib[6] = {CTL_NET, PF_ROUTE, 0, family, NET_RT_DUMP, 0};
    size_t needed = 0;
    if (sysctl(mib, 6, NULL, &needed, NULL, 0) < 0) return errno;
    // The table may grow between the two calls.
    needed += needed / 4 + 4096;
    uint8_t *buffer = malloc(needed);
    if (buffer == NULL) return ENOMEM;
    if (sysctl(mib, 6, buffer, &needed, NULL, 0) < 0) {
        int error = errno;
        free(buffer);
        return error;
    }
    int32_t found = 0;
    size_t offset = 0;
    while (offset + sizeof(struct rt_msghdr) <= needed && found < capacity) {
        struct rt_msghdr header;
        memcpy(&header, buffer + offset, sizeof(header));
        if (header.rtm_msglen < sizeof(header) || offset + header.rtm_msglen > needed) break;
        if (header.rtm_version == RTM_VERSION && troute_parse(buffer + offset, header.rtm_msglen, family, &entries[found])) {
            found++;
        }
        offset += header.rtm_msglen;
    }
    free(buffer);
    *count = found;
    return 0;
}
