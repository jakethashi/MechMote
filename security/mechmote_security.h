#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Session storage must be 16-byte aligned, 1024 bytes, exclusively owned.
 * Initialize once and clear on each disconnect, failure and before disposal.
 * All buffers are non-null, disjoint, and of the exact sizes specified.
 * Entropy comes from the platform CSPRNG for each new handshake.
 */
void mm_init(void *state);
void mm_clear(void *state);
bool mm_valid_record(const uint8_t record[97]);
bool mm_record(const uint8_t pin[6], const uint8_t salt[16], uint8_t record[97]);
bool mm_client_start(void *state, const uint8_t pin[6], const uint8_t salt[16], const uint8_t entropy[32], uint8_t share[65]);
bool mm_board_reply(void *state, const uint8_t record[97], const uint8_t salt[16], const uint8_t entropy[32], const uint8_t share[65], uint8_t reply[97]);
bool mm_client_finish(void *state, const uint8_t reply[97], uint8_t proof[32]);
bool mm_board_finish(void *state, const uint8_t proof[32]);
size_t mm_seal(void *state, const uint8_t *input, size_t length, uint8_t *out, size_t capacity);
size_t mm_open(void *state, const uint8_t *input, size_t length, uint8_t *out, size_t capacity);
#ifdef __cplusplus
}
#endif
