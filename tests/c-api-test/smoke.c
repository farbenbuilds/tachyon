#include "tachyon.h"

#include <assert.h>
#include <stdint.h>
#include <string.h>

static ptrdiff_t dummy_recv(uint8_t *buf, size_t len, void *user_data) {
    (void)buf;
    (void)len;
    (void)user_data;
    return 0;
}

static ptrdiff_t dummy_send(const uint8_t *buf, size_t len, void *user_data) {
    (void)buf;
    (void)user_data;
    return (ptrdiff_t)len;
}

static _Alignas(64) unsigned char frame_storage[1024];
static _Alignas(64) unsigned char tx_storage[4096];
static _Alignas(64) unsigned char write_storage[256];
static _Alignas(64) unsigned char close_storage[64];
static _Alignas(64) unsigned char scratch_storage[64];
static _Alignas(64) unsigned char io_read_storage[512];
static _Alignas(64) unsigned char io_write_storage[512];
static _Alignas(64) unsigned char conn_storage[65536];

int main(void) {
    assert(tachyon_abi_version() == TACHYON_ABI_VERSION);
    assert(strcmp(tachyon_version_string(), "0.1.5") == 0);

    assert(tachyon_conn_get_size() > 0);
    assert(tachyon_conn_get_size() <= sizeof(conn_storage));
    assert(tachyon_conn_get_align() <= 64);
    assert(tachyon_tx_node_get_size() > 0);
    assert(tachyon_tx_node_get_align() <= 64);
    assert(4 * tachyon_tx_node_get_size() <= sizeof(tx_storage));

    const char *valid = "h\xc3\xa9llo";
    assert(tachyon_utf8_validate((const uint8_t *)valid, strlen(valid)) == TACHYON_OK);
    const uint8_t invalid[] = {0xfe, 0x60};
    assert(tachyon_utf8_validate(invalid, sizeof(invalid)) == TACHYON_ERR_INVALID_UTF8);
    assert(tachyon_utf8_validate(NULL, 0) == TACHYON_OK);
    assert(tachyon_utf8_validate(NULL, 1) == TACHYON_ERR_INVALID_ARGUMENT);

    unsigned char raw_key[16];
    memcpy(raw_key, "the sample nonce", 16);
    char encoded_key[24];
    assert(tachyon_handshake_encode_key(raw_key, encoded_key) == TACHYON_OK);
    assert(memcmp(encoded_key, "dGhlIHNhbXBsZSBub25jZQ==", 24) == 0);

    const char *sample_key = "dGhlIHNhbXBsZSBub25jZQ==";
    char accept_token[28];
    assert(tachyon_handshake_accept_token(sample_key, strlen(sample_key), accept_token) == TACHYON_OK);
    assert(memcmp(accept_token, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", 28) == 0);
    assert(tachyon_handshake_valid_client_key(sample_key, strlen(sample_key)) == TACHYON_OK);
    assert(tachyon_handshake_valid_client_key("short", 5) == TACHYON_ERR_PROTOCOL);

    tachyon_conn_config config;
    memset(&config, 0, sizeof(config));
    config.role = TACHYON_ROLE_SERVER;
    config.auto_apply_mask = 1;
    config.auto_close = 1;
    config.auto_pong = 1;
    config.writev = 1;
    config.max_message_size = (size_t)64 << 20;
    config.writev_threshold = 1024;
    config.frame_buffer = frame_storage;
    config.frame_len = sizeof(frame_storage);
    config.tx_nodes = tx_storage;
    config.tx_count = 4;
    config.write_buffer = write_storage;
    config.write_len = sizeof(write_storage);
    config.close_buffer = close_storage;
    config.close_len = sizeof(close_storage);
    config.mask_scratch = scratch_storage;
    config.mask_scratch_len = sizeof(scratch_storage);
    config.io_read_buffer = io_read_storage;
    config.io_read_len = sizeof(io_read_storage);
    config.io_write_buffer = io_write_storage;
    config.io_write_len = sizeof(io_write_storage);

    int result = -1;
    void *conn = tachyon_conn_init(
        conn_storage,
        tachyon_conn_get_size(),
        NULL,
        dummy_recv,
        dummy_send,
        &config,
        &result);
    assert(conn != NULL);
    assert(result == TACHYON_OK);
    assert(tachyon_conn_is_closed(conn) == 0);
    assert(tachyon_conn_is_at_wire_boundary(conn) == 1);

    size_t pending = 99;
    assert(tachyon_conn_tx_pending(conn, &pending) == TACHYON_OK);
    assert(pending == 0);

    assert(tachyon_conn_set_auto_close(conn, 1) == TACHYON_OK);
    assert(tachyon_conn_set_auto_pong(conn, 1) == TACHYON_OK);
    assert(tachyon_conn_set_auto_apply_mask(conn, 1) == TACHYON_OK);
    assert(tachyon_conn_set_writev(conn, 1) == TACHYON_OK);
    assert(tachyon_conn_set_writev_threshold(conn, 1024) == TACHYON_OK);
    assert(tachyon_conn_set_max_message_size(conn, (size_t)64 << 20) == TACHYON_OK);

    assert(tachyon_conn_deinit(conn) == TACHYON_OK);
    assert(tachyon_conn_deinit(conn) == TACHYON_ERR_INVALID_ARGUMENT);
    assert(tachyon_conn_is_closed(conn) == TACHYON_ERR_INVALID_ARGUMENT);
    return 0;
}
