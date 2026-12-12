#ifndef TACHYON_H
#define TACHYON_H

/*
 * tachyon C ABI, revision 1.
 *
 * The header is C11 and exposes no Zig types. Callback returns use ptrdiff_t
 * from <stddef.h> and fixed-width wire values use <stdint.h>. A handle is
 * allocated by the caller: reserve tachyon_conn_get_size() bytes at
 * tachyon_conn_get_align() and pass that memory to tachyon_conn_init. The
 * library never allocates, opens a socket, starts a thread, or reads ambient
 * state for a handle.
 *
 * One handle is not thread-safe. Serialize every call for one handle.
 * Callbacks run on the calling thread. A callback must not call any function
 * that takes the handle, and no callback may retain the buffer it receives.
 * The handle and every caller-owned buffer must outlive it.
 */

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Revision 1 is the initial tachyon ABI. Grow the revision only with a
 * compatible extension or a documented layout change. */
#define TACHYON_ABI_VERSION 1

/* Fixed protocol lengths shared by the structs, prototypes, and docs. */
#define TACHYON_MASK_SEED_LEN 32
#define TACHYON_CLIENT_KEY_LEN 16
#define TACHYON_CLIENT_KEY_BASE64_LEN 24
#define TACHYON_ACCEPT_TOKEN_LEN 28

enum tachyon_result {
    TACHYON_OK = 0,
    TACHYON_PROGRESS = 1,
    TACHYON_ERR_PROTOCOL = -1,
    TACHYON_ERR_CALLBACK = -2,
    TACHYON_ERR_INVALID_ARGUMENT = -3,
    TACHYON_ERR_QUEUE_FULL = -4,
    TACHYON_ERR_REENTRANT = -5,
    TACHYON_ERR_INVALID_UTF8 = -6,
    TACHYON_ERR_CLOSED = -7,
    TACHYON_ERR_WOULD_BLOCK = -8,
    TACHYON_ERR_BUFFER_TOO_SHORT = -9,
    TACHYON_ERR_HANDSHAKE = -10
};

enum tachyon_role {
    TACHYON_ROLE_CLIENT = 0,
    TACHYON_ROLE_SERVER = 1
};

enum tachyon_opcode {
    TACHYON_OPCODE_CONTINUATION = 0x0,
    TACHYON_OPCODE_TEXT = 0x1,
    TACHYON_OPCODE_BINARY = 0x2,
    TACHYON_OPCODE_CLOSE = 0x8,
    TACHYON_OPCODE_PING = 0x9,
    TACHYON_OPCODE_PONG = 0xa
};

/*
 * Receives at most len bytes into buf. Returns the number of bytes written,
 * which must be in 1..len, or 0 only at end of stream, or a negative value on
 * failure. A zero-length len is not requested in normal operation.
 */
typedef ptrdiff_t (*tachyon_recv_callback)(
    uint8_t *buf,
    size_t len,
    void *user_data
);

/*
 * Sends at most len bytes from buf. Returns the number of bytes accepted,
 * which must be in 1..len, or a negative value on failure. A short write is
 * allowed and the remainder is retried. Zero and negative both fail the call.
 */
typedef ptrdiff_t (*tachyon_send_callback)(
    const uint8_t *buf,
    size_t len,
    void *user_data
);

/*
 * One inbound frame. payload borrows the connection frame buffer and is valid
 * until the next read on that handle; it is NULL only when payload_len is 0.
 * masked and has_masking_key are set together when the delivered payload is
 * still masked and masking_key holds the key.
 */
typedef struct tachyon_frame {
    uint8_t fin;
    uint8_t opcode;
    uint8_t rsv1;
    uint8_t masked;
    uint8_t has_masking_key;
    uint8_t masking_key[4];
    const uint8_t *payload;
    size_t payload_len;
} tachyon_frame;

/*
 * Construction-time configuration. Every pointer is caller-owned and must
 * outlive the handle. Buffers must be pairwise disjoint and must not overlap
 * mem[0..tachyon_conn_get_size()]; tachyon_conn_init rejects both. frame_buffer
 * must be non-empty and hold the largest accepted inbound payload. tx_nodes is
 * a bounded transmit ring of tachyon_tx_node_get_size() bytes per node.
 * write_buffer is the composition buffer and must exceed the 15-byte maximum
 * frame header. close_buffer holds synthesized close replies and needs at
 * least 2 bytes. mask_scratch is optional. io_read_buffer and io_write_buffer
 * back the C callback adapters; io_read_buffer must be non-empty. mask_seed
 * points at TACHYON_MASK_SEED_LEN random bytes and is required for a client; it
 * is ignored for a server.
 */
typedef struct tachyon_conn_config {
    uint8_t role;
    uint8_t auto_apply_mask;
    uint8_t auto_close;
    uint8_t auto_pong;
    uint8_t writev;
    uint8_t allow_rsv1;
    size_t max_message_size;
    size_t writev_threshold;
    uint8_t *frame_buffer;
    size_t frame_len;
    void *tx_nodes;
    size_t tx_count;
    uint8_t *write_buffer;
    size_t write_len;
    uint8_t *close_buffer;
    size_t close_len;
    uint8_t *mask_scratch;
    size_t mask_scratch_len;
    uint8_t *io_read_buffer;
    size_t io_read_len;
    uint8_t *io_write_buffer;
    size_t io_write_len;
    const uint8_t *mask_seed;
} tachyon_conn_config;

size_t tachyon_conn_get_size(void);
size_t tachyon_conn_get_align(void);
size_t tachyon_tx_node_get_size(void);
size_t tachyon_tx_node_get_align(void);

uint32_t tachyon_abi_version(void);
const char *tachyon_version_string(void);

/*
 * Initializes a handle in caller-owned memory. mem_len must be at least
 * tachyon_conn_get_size() and mem must meet tachyon_conn_get_align(). recv_fn,
 * send_fn, and config are mandatory. No config buffer may overlap
 * mem[0..tachyon_conn_get_size()]. On success the handle is returned and
 * *result_out is TACHYON_OK. On failure NULL is returned and *result_out holds
 * TACHYON_ERR_INVALID_ARGUMENT or a mapped error. result_out may be NULL. Call
 * tachyon_conn_deinit before reinitializing the same memory; reinitializing a
 * live handle is forbidden.
 */
void *tachyon_conn_init(
    void *mem,
    size_t mem_len,
    void *user_data,
    tachyon_recv_callback recv_fn,
    tachyon_send_callback send_fn,
    const tachyon_conn_config *config,
    int *result_out
);

/* Invalidates a handle without releasing caller memory. */
int tachyon_conn_deinit(void *conn);

/*
 * Reads one raw frame. Automatic pong and close replies are written and
 * flushed before the call returns. Invalidates the previous frame payload.
 */
int tachyon_conn_read_frame(void *conn, tachyon_frame *out);

/*
 * Validates and queues one outbound frame, then drains it into the writer
 * buffer. The payload remains borrowed by the queued frame: it must stay valid
 * and immutable until tachyon_conn_tx_pending reports zero for that frame, or
 * until tachyon_conn_flush succeeds. Automatic reply buffers are copied by the
 * connection and do not extend the caller payload lifetime. Call
 * tachyon_conn_flush for a buffered writer. Clients apply a mask automatically
 * when auto_apply_mask is enabled.
 */
int tachyon_conn_write_frame(void *conn, uint8_t fin, uint8_t opcode, const uint8_t *payload, size_t payload_len);

/* Drains queued frames and flushes the writer adapter. */
int tachyon_conn_flush(void *conn);

/*
 * Clears the read latch and inbound partial state. Safe only when
 * tachyon_conn_is_at_wire_boundary reports 1 or when the transport is being
 * discarded; a mid-frame read failure leaves the reader advanced.
 */
int tachyon_conn_reset(void *conn);

/*
 * Clears the transmit queue, the write latch, and the closed flag. Safe only
 * when the transport is being discarded, because partial bytes cannot be
 * resumed and queued payloads are abandoned.
 */
int tachyon_conn_reset_tx(void *conn);

/* Returns 1 when closed, 0 when open, or a negative result. */
int tachyon_conn_is_closed(void *conn);

/* Returns 1 at a frame boundary, 0 otherwise, or a negative result. */
int tachyon_conn_is_at_wire_boundary(void *conn);

/* Stores the queued frame count in *pending. */
int tachyon_conn_tx_pending(void *conn, size_t *pending);

int tachyon_conn_set_auto_close(void *conn, uint8_t enabled);
int tachyon_conn_set_auto_pong(void *conn, uint8_t enabled);
int tachyon_conn_set_auto_apply_mask(void *conn, uint8_t enabled);
int tachyon_conn_set_writev(void *conn, uint8_t enabled);
int tachyon_conn_set_writev_threshold(void *conn, size_t threshold);
int tachyon_conn_set_max_message_size(void *conn, size_t max_message_size);

/* Returns TACHYON_OK for valid UTF-8 and TACHYON_ERR_INVALID_UTF8 otherwise. */
int tachyon_utf8_validate(const uint8_t *data, size_t len);

/* Encodes TACHYON_CLIENT_KEY_LEN raw key bytes as the
 * TACHYON_CLIENT_KEY_BASE64_LEN Sec-WebSocket-Key value. */
int tachyon_handshake_encode_key(
    const uint8_t key[TACHYON_CLIENT_KEY_LEN],
    char out[TACHYON_CLIENT_KEY_BASE64_LEN]
);

/*
 * Validates the client key and derives the TACHYON_ACCEPT_TOKEN_LEN
 * Sec-WebSocket-Accept token. An invalid key returns TACHYON_ERR_PROTOCOL; a
 * NULL key or a zero key_len returns TACHYON_ERR_INVALID_ARGUMENT.
 */
int tachyon_handshake_accept_token(
    const char *key,
    size_t key_len,
    char out[TACHYON_ACCEPT_TOKEN_LEN]
);

/* Returns TACHYON_OK for a canonical TACHYON_CLIENT_KEY_BASE64_LEN client key,
 * TACHYON_ERR_PROTOCOL otherwise. A NULL key or zero length is an invalid
 * argument. */
int tachyon_handshake_valid_client_key(const char *key, size_t key_len);

#ifdef __cplusplus
}
#endif

#endif
