// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <stdint.h>
#include <stddef.h>

typedef struct UTMFlClashSession UTMFlClashSession;

// Returns a connected datagram fd, or a negative error. The caller owns both
// the fd and the session and must release them separately.
int32_t utm_flclash_start(const uint8_t *profile, size_t size, const uint8_t *mac, UTMFlClashSession **session);
void utm_flclash_stop(UTMFlClashSession *session);
