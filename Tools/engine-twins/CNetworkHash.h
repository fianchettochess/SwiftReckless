// Streaming SHA-256 for network artifact integrity, FIPS 180-4.
#ifndef C{Engine}NetworkHash_H
#define C{Engine}NetworkHash_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct {
    uint32_t state[8];
    uint8_t buffer[64];
    uint64_t total_bytes;
    size_t buffer_count;
} {p}_network_hash_context;
void {p}_network_hash_init({p}_network_hash_context *context);
void {p}_network_hash_update({p}_network_hash_context *context, const uint8_t *bytes, size_t count);
void {p}_network_hash_finalize({p}_network_hash_context *context, uint8_t digest[32]);
#ifdef __cplusplus
}
#endif
#endif
