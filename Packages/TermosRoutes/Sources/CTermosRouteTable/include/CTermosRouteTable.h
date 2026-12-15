#ifndef CTERMOS_ROUTE_TABLE_H
#define CTERMOS_ROUTE_TABLE_H

#include <stddef.h>
#include <stdint.h>

#define TROUTE_GATEWAY_NONE 0
#define TROUTE_GATEWAY_ADDRESS 1
#define TROUTE_GATEWAY_LINK 2

/// One entry of the kernel routing table as RTM_GET reports it.
typedef struct {
    /// AF_INET or AF_INET6.
    int32_t family;
    uint8_t destination[16];
    /// Prefix length of the entry; 32 or 128 for host routes.
    int32_t prefix;
    /// RTF_* flags of the entry.
    int32_t flags;
    int32_t gatewayKind;
    uint8_t gateway[16];
    /// Interface index of a link-local IPv6 gateway, else 0.
    uint32_t gatewayScope;
    /// Name of the interface the entry sends through, empty when the kernel did not report one.
    char interfaceName[16];
    uint32_t interfaceIndex;
} troute_entry;

/// Looks up `address` (4 or 16 bytes of `family`) in the routing table without changing it.
/// With `prefix` < 0 the best match is returned. With a prefix, only an entry with exactly that
/// destination and prefix is returned. Returns 0 and sets `*found` to 1 or 0, or an errno value.
/// Any user may call it.
int troute_lookup(int32_t family, const uint8_t *address, int32_t prefix, troute_entry *entry, int32_t *found);

/// Reads one routing message (an `rt_msghdr` and its addresses) of `length` bytes into `entry`.
/// Returns 1 when it holds a destination of `family`, else 0. Addresses shorter than their
/// family needs are not read.
int troute_parse(const uint8_t *message, size_t length, int32_t family, troute_entry *entry);

/// Reads up to `capacity` entries of `family` from the routing table into `entries` and sets
/// `*count`. Returns 0 or an errno value. Any user may call it.
int troute_dump(int32_t family, troute_entry *entries, int32_t capacity, int32_t *count);

#endif
