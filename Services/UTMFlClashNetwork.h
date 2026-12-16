// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

typedef struct UTMFlClashSession UTMFlClashSession;

// Returns a connected datagram fd, or a negative error. The caller owns both
// the fd and the session and must release them separately.
int32_t utm_flclash_start(const uint8_t *profile, size_t size, const uint8_t *mac, const char *selections, UTMFlClashSession **session);
void utm_flclash_stop(UTMFlClashSession *session);

// A null result indicates failure. The caller releases each JSON result with utm_flclash_free.
char *utm_flclash_preview(const uint8_t *profile, size_t size);
char *utm_flclash_nodes(const UTMFlClashSession *session, const char *group, const char *node, bool reconnect, bool delay);
void utm_flclash_free(char *result);
