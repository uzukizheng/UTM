// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

typedef struct UTMFlClashSession UTMFlClashSession;

typedef struct {
    size_t trustedRules;
    bool allowRemote;
    bool subscription;
} UTMFlClashSource;

int32_t utm_flclash_check_local(const uint8_t *profile, size_t size);

// Privacy settings are host-owned JSON separate from the profile. A null value
// enables both protections. Only the first trustedRules entries are locally
// authored and eligible for host DNS. The same contract applies on reload.
// network is an aligned private IPv4 /30 network address in host byte order.
// Returns a connected datagram fd, or a negative error. The caller owns both
// the fd and the session and must release them separately.
int32_t utm_flclash_start(const uint8_t *profile, size_t size, const uint8_t *mac, uint32_t network, const char *selections, const char *privacy, UTMFlClashSource source, UTMFlClashSession **session);
void utm_flclash_stop(UTMFlClashSession *session);
bool utm_flclash_valid_host_domains(const char *domains);

// A null result indicates failure. The caller releases each JSON result with utm_flclash_free.
char *utm_flclash_preview(const uint8_t *profile, size_t size);
char *utm_flclash_nodes(const UTMFlClashSession *session, const char *group, const char *node, bool delay);
void utm_flclash_free(char *result);

// Validate/normalize subscription content without connecting. The caller frees the JSON string.
char *utm_flclash_subscription(const uint8_t *bytes, size_t size);
int32_t utm_flclash_reload(const UTMFlClashSession *session, const uint8_t *bytes, size_t size, const char *selections, const char *privacy, UTMFlClashSource source);
char *utm_flclash_connections(const UTMFlClashSession *session);
// Zero closes all guest connections of this session only.
int64_t utm_flclash_disconnect(const UTMFlClashSession *session, uint64_t sequence);
char *utm_flclash_compose(const uint8_t *profile, size_t size, const char *edits);
char *utm_flclash_monitor(const UTMFlClashSession *session, const char *command);
