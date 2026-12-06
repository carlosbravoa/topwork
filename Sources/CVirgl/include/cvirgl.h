// A thin C layer over virglrenderer and CGL for the prototype GPU device.
// Every function must be called from the same thread: the OpenGL contexts are bound to it.
#ifndef CVIRGL_H
#define CVIRGL_H

#include <stdbool.h>
#include <stdint.h>
#include <sys/uio.h>

/// Creates the OpenGL contexts and starts virglrenderer. Returns 0 on success.
int vg_init(void);
/// The OpenGL version and renderer string of the host context.
const char *vg_host_description(void);
/// Drops every context and resource. Used when the guest resets the device.
void vg_reset(void);

void vg_capset_info(uint32_t index, uint32_t *capset_id, uint32_t *max_version, uint32_t *max_size);
void vg_fill_caps(uint32_t capset_id, uint32_t version, void *buffer);

int vg_resource_create(
    uint32_t handle, uint32_t target, uint32_t format, uint32_t bind, uint32_t width,
    uint32_t height, uint32_t depth, uint32_t array_size, uint32_t last_level,
    uint32_t nr_samples, uint32_t flags);
void vg_resource_unref(uint32_t handle);
/// Copies the iovec array; the memory it points to must stay valid until vg_detach.
int vg_attach(uint32_t handle, const struct iovec *iov, uint32_t count);
void vg_detach(uint32_t handle);
int vg_transfer(
    bool to_host, uint32_t handle, uint32_t ctx, uint32_t level, uint32_t stride,
    uint32_t layer_stride, uint32_t x, uint32_t y, uint32_t z, uint32_t w, uint32_t h,
    uint32_t d, uint64_t offset);

int vg_ctx_create(uint32_t ctx, uint32_t name_length, const char *name);
void vg_ctx_destroy(uint32_t ctx);
void vg_ctx_attach(uint32_t ctx, uint32_t handle);
void vg_ctx_detach(uint32_t ctx, uint32_t handle);
int vg_submit(void *buffer, uint32_t ctx, uint32_t word_count);

int vg_create_fence(uint32_t fence, uint32_t ctx);
/// Lets virglrenderer check its fences. Returns true and the highest signalled fence if any
/// fence was signalled since the last call.
bool vg_poll(uint32_t *fence);

/// Reads a 2D resource as BGRA, top row first. `out` must hold width * height * 4 bytes.
int vg_read_resource(uint32_t handle, uint32_t width, uint32_t height, void *out);
/// Returns the pixels of a cursor resource (to be freed by the caller), or NULL.
void *vg_cursor(uint32_t handle, uint32_t *width, uint32_t *height);

#endif
