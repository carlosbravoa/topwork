#define GL_SILENCE_DEPRECATION
#include "cvirgl.h"

#include <IOSurface/IOSurface.h>
#include <OpenGL/CGLIOSurface.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <virglrenderer.h>

// Same layout as virglrenderer's own definition, which is not in its public header.
struct virgl_box {
    uint32_t x, y, z;
    uint32_t w, h, d;
};

static CGLPixelFormatObj pixel_format;
// Never used by virglrenderer. All its contexts share objects with this one, so the scanout
// texture can be read here without touching the state virglrenderer tracks.
static CGLContextObj root_context;
static bool fence_signalled;
static uint32_t latest_fence;
static char description[256];
static int cookie;

static virgl_renderer_gl_context create_context(
    void *unused, int scanout, struct virgl_renderer_gl_ctx_param *param)
{
    // Apple's OpenGL stops at 4.1 core. virglrenderer asks for newer versions first.
    if (param->major_ver > 4 || (param->major_ver == 4 && param->minor_ver > 1)) return NULL;
    CGLContextObj context = NULL;
    if (CGLCreateContext(pixel_format, root_context, &context) != kCGLNoError) return NULL;
    return context;
}

static void destroy_context(void *unused, virgl_renderer_gl_context context)
{
    if (CGLGetCurrentContext() == context) CGLSetCurrentContext(NULL);
    CGLDestroyContext(context);
}

static int make_current(void *unused, int scanout, virgl_renderer_gl_context context)
{
    // Contexts share textures. What one drew has to be flushed before another reads it.
    if (CGLGetCurrentContext() && CGLGetCurrentContext() != context) glFlush();
    return CGLSetCurrentContext(context) == kCGLNoError ? 0 : -1;
}

static void write_fence(void *unused, uint32_t fence)
{
    fence_signalled = true;
    latest_fence = fence;
}

// Signalled context fences wait here until the device collects them. With the server in
// thread mode the callback can come from another thread.
#include <pthread.h>
static pthread_mutex_t fence_lock = PTHREAD_MUTEX_INITIALIZER;
static struct vg_context_fence context_fences[4096];
static uint32_t context_fence_count;
static bool vulkan_running;

static void write_context_fence(void *unused, uint32_t ctx, uint32_t ring, uint64_t fence)
{
    pthread_mutex_lock(&fence_lock);
    if (context_fence_count < 4096)
        context_fences[context_fence_count++] = (struct vg_context_fence){ctx, ring, fence};
    pthread_mutex_unlock(&fence_lock);
}

uint32_t vg_take_context_fences(struct vg_context_fence *out, uint32_t capacity)
{
    pthread_mutex_lock(&fence_lock);
    uint32_t count = context_fence_count < capacity ? context_fence_count : capacity;
    memcpy(out, context_fences, count * sizeof *out);
    memmove(context_fences, context_fences + count,
        (context_fence_count - count) * sizeof *out);
    context_fence_count -= count;
    pthread_mutex_unlock(&fence_lock);
    return count;
}

int vg_create_context_fence(uint32_t ctx, uint32_t ring, uint64_t fence)
{
    return virgl_renderer_context_create_fence(ctx, 0, ring, fence);
}

uint32_t vg_gl_error(void) { return CGLGetCurrentContext() ? glGetError() : 0; }

bool vg_has_vulkan(void) { return vulkan_running; }

static struct virgl_renderer_callbacks callbacks = {
    .version = 3,
    .write_context_fence = write_context_fence,
    .write_fence = write_fence,
    .create_gl_context = create_context,
    .destroy_gl_context = destroy_context,
    .make_current = make_current,
};

int vg_init(bool vulkan)
{
    CGLPixelFormatAttribute attributes[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_GL4_Core,
        kCGLPFAAccelerated,
        kCGLPFAColorSize, (CGLPixelFormatAttribute)32,
        kCGLPFADepthSize, (CGLPixelFormatAttribute)24,
        (CGLPixelFormatAttribute)0,
    };
    GLint count = 0;
    if (CGLChoosePixelFormat(attributes, &pixel_format, &count) != kCGLNoError) return -1;
    if (CGLCreateContext(pixel_format, NULL, &root_context) != kCGLNoError) return -2;
    int flags = 0;
    if (vulkan) flags = VIRGL_RENDERER_VENUS | VIRGL_RENDERER_RENDER_SERVER;
    int result = virgl_renderer_init(&cookie, flags, &callbacks);
    if (result != 0 && flags != 0) {
        // Fall back to OpenGL only.
        flags = 0;
        result = virgl_renderer_init(&cookie, 0, &callbacks);
    }
    if (result != 0) return result;
    vulkan_running = flags != 0;
    snprintf(description, sizeof description, "OpenGL %s, %s",
        (const char *)glGetString(GL_VERSION), (const char *)glGetString(GL_RENDERER));
    return 0;
}

const char *vg_host_description(void) { return description; }

void vg_reset(void)
{
    virgl_renderer_reset();
    fence_signalled = false;
}

void vg_capset_info(uint32_t index, uint32_t *capset_id, uint32_t *max_version, uint32_t *max_size)
{
    // Index 0 is VIRGL (1), index 1 is VIRGL2 (2), index 2 is VENUS (4).
    *capset_id = index == 2 ? 4 : index + 1;
    virgl_renderer_get_cap_set(*capset_id, max_version, max_size);
}

void vg_fill_caps(uint32_t capset_id, uint32_t version, void *buffer)
{
    virgl_renderer_fill_caps(capset_id, version, buffer);
    // Probing the host's limits asks Apple's OpenGL for values it does not know, which leaves
    // GL_INVALID_ENUM pending in whichever context is current. virglrenderer checks for errors
    // after every guest command and then refuses that context for good, so with context types
    // (where the guest asks for the capset after its contexts exist) the desktop went black.
    if (CGLGetCurrentContext()) while (glGetError() != GL_NO_ERROR) {}
    // TOPWORK_GL_LEGACY=1 holds the guest at OpenGL 2.1 and ES 2.0, to tell a problem in
    // ES 3.0 from one elsewhere. It lowers the GLSL level the guest sees to 120; glsl_level
    // is the field of struct virgl_caps_v1 after max_version, four format masks of 16 words
    // each, and one word of flags: word 66.
    if ((capset_id == 1 || capset_id == 2) && getenv("TOPWORK_GL_LEGACY"))
        ((uint32_t *)buffer)[66] = 120;
}

int vg_resource_create(
    uint32_t handle, uint32_t target, uint32_t format, uint32_t bind, uint32_t width,
    uint32_t height, uint32_t depth, uint32_t array_size, uint32_t last_level,
    uint32_t nr_samples, uint32_t flags)
{
    struct virgl_renderer_resource_create_args args = {
        .handle = handle, .target = target, .format = format, .bind = bind,
        .width = width, .height = height, .depth = depth, .array_size = array_size,
        .last_level = last_level, .nr_samples = nr_samples, .flags = flags,
    };
    return virgl_renderer_resource_create(&args, NULL, 0);
}

void vg_detach(uint32_t handle)
{
    struct iovec *iov = NULL;
    int count = 0;
    virgl_renderer_resource_detach_iov(handle, &iov, &count);
    free(iov);
}

void vg_resource_unref(uint32_t handle)
{
    vg_detach(handle);
    virgl_renderer_resource_unref(handle);
}

int vg_attach(uint32_t handle, const struct iovec *iov, uint32_t count)
{
    // virglrenderer keeps the pointer and hands it back on detach.
    struct iovec *copy = malloc(sizeof(struct iovec) * (count ? count : 1));
    if (!copy) return -1;
    memcpy(copy, iov, sizeof(struct iovec) * count);
    int result = virgl_renderer_resource_attach_iov(handle, copy, count);
    if (result != 0) free(copy);
    return result;
}

int vg_transfer(
    bool to_host, uint32_t handle, uint32_t ctx, uint32_t level, uint32_t stride,
    uint32_t layer_stride, uint32_t x, uint32_t y, uint32_t z, uint32_t w, uint32_t h,
    uint32_t d, uint64_t offset)
{
    struct virgl_box box = {x, y, z, w, h, d};
    if (to_host) {
        return virgl_renderer_transfer_write_iov(
            handle, ctx, level, stride, layer_stride, &box, offset, NULL, 0);
    }
    return virgl_renderer_transfer_read_iov(
        handle, ctx, level, stride, layer_stride, &box, offset, NULL, 0);
}

int vg_ctx_create(uint32_t ctx, uint32_t name_length, const char *name)
{
    return virgl_renderer_context_create(ctx, name_length, name);
}

int vg_ctx_create_with_capset(uint32_t ctx, uint32_t capset_id, uint32_t name_length, const char *name)
{
    return virgl_renderer_context_create_with_flags(ctx, capset_id, name_length, name);
}

int vg_resource_create_blob(
    uint32_t handle, uint32_t ctx, uint32_t blob_mem, uint32_t blob_flags, uint64_t blob_id,
    uint64_t size, const struct iovec *iov, uint32_t count)
{
    struct iovec *copy = NULL;
    if (count) {
        copy = malloc(sizeof(struct iovec) * count);
        if (!copy) return -1;
        memcpy(copy, iov, sizeof(struct iovec) * count);
    }
    struct virgl_renderer_resource_create_blob_args args = {
        .res_handle = handle, .ctx_id = ctx, .blob_mem = blob_mem, .blob_flags = blob_flags,
        .blob_id = blob_id, .size = size, .iovecs = copy, .num_iovs = count,
    };
    int result = virgl_renderer_resource_create_blob(&args);
    if (result != 0) free(copy);
    return result;
}

int vg_resource_map(uint32_t handle, void **pointer, uint64_t *size, uint32_t *map_info)
{
    int result = virgl_renderer_resource_map(handle, pointer, size);
    if (result == 0) virgl_renderer_resource_get_map_info(handle, map_info);
    return result;
}

int vg_resource_unmap(uint32_t handle) { return virgl_renderer_resource_unmap(handle); }

void vg_ctx_destroy(uint32_t ctx) { virgl_renderer_context_destroy(ctx); }
void vg_ctx_attach(uint32_t ctx, uint32_t handle) { virgl_renderer_ctx_attach_resource(ctx, handle); }
void vg_ctx_detach(uint32_t ctx, uint32_t handle) { virgl_renderer_ctx_detach_resource(ctx, handle); }

int vg_submit(void *buffer, uint32_t ctx, uint32_t word_count)
{
    return virgl_renderer_submit_cmd(buffer, ctx, word_count);
}

int vg_create_fence(uint32_t fence, uint32_t ctx) { return virgl_renderer_create_fence(fence, ctx); }

bool vg_poll(uint32_t *fence)
{
    virgl_renderer_poll();
    if (!fence_signalled) return false;
    fence_signalled = false;
    *fence = latest_fence;
    return true;
}

int vg_read_resource(uint32_t handle, uint32_t width, uint32_t height, void *out)
{
    struct virgl_renderer_resource_info info;
    if (virgl_renderer_resource_get_info(handle, &info) != 0) return -1;
    if (info.tex_id == 0 || info.width != width || info.height != height) return -2;

    if (CGLGetCurrentContext()) glFlush();
    CGLSetCurrentContext(root_context);

    static GLuint framebuffer;
    if (!framebuffer) glGenFramebuffers(1, &framebuffer);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, info.tex_id, 0);
    int result = 0;
    if (glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
        glPixelStorei(GL_PACK_ALIGNMENT, 4);
        glReadPixels(0, 0, width, height, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, out);
        // Flag 1 is Y_0_TOP. Found by test: those resources come out of glReadPixels bottom
        // row first, so their rows are swapped. The guest's scanout buffers have the flag.
        if (info.flags & 1) {
            size_t row = (size_t)width * 4;
            uint8_t *scratch = malloc(row);
            uint8_t *pixels = out;
            for (uint32_t y = 0; scratch && y < height / 2; y++) {
                uint8_t *top = pixels + y * row;
                uint8_t *bottom = pixels + (height - 1 - y) * row;
                memcpy(scratch, top, row);
                memcpy(top, bottom, row);
                memcpy(bottom, scratch, row);
            }
            free(scratch);
        }
    } else {
        result = -3;
    }
    glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);

    // Hands the thread back to a context virglrenderer knows about.
    virgl_renderer_force_ctx_0();
    return result;
}

int vg_copy_resource_to_surface(
    uint32_t handle, void *surface, uint32_t x, uint32_t y, uint32_t width, uint32_t height)
{
    struct virgl_renderer_resource_info info;
    if (virgl_renderer_resource_get_info(handle, &info) != 0) return -1;
    if (info.tex_id == 0 || x + width > info.width || y + height > info.height) return -2;
    IOSurfaceRef target = surface;
    if (IOSurfaceGetWidth(target) != width || IOSurfaceGetHeight(target) != height) return -4;

    if (CGLGetCurrentContext()) glFlush();
    CGLSetCurrentContext(root_context);

    static GLuint framebuffers[2];
    if (!framebuffers[0]) glGenFramebuffers(2, framebuffers);
    // The IOSurface as a texture of this context: what is drawn into it is the surface.
    GLuint texture = 0;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_RECTANGLE, texture);
    int result = 0;
    if (CGLTexImageIOSurface2D(root_context, GL_TEXTURE_RECTANGLE, GL_RGBA, (GLsizei)width,
            (GLsizei)height, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, target, 0) != kCGLNoError) {
        result = -5;
    }
    if (result == 0) {
        glBindFramebuffer(GL_READ_FRAMEBUFFER, framebuffers[0]);
        glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, info.tex_id, 0);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, framebuffers[1]);
        glFramebufferTexture2D(
            GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE, texture, 0);
        if (glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE
            && glCheckFramebufferStatus(GL_DRAW_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
            glDisable(GL_SCISSOR_TEST);
            glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
            // Row 0 of the IOSurface is the picture's top row. Which row of the texture that
            // is depends on the resource: see the note in vg_read_resource.
            if (info.flags & 1) {
                GLint bottom = (GLint)(info.height - y - height);
                glBlitFramebuffer((GLint)x, bottom, (GLint)(x + width), bottom + (GLint)height,
                    0, (GLint)height, (GLint)width, 0, GL_COLOR_BUFFER_BIT, GL_NEAREST);
            } else {
                glBlitFramebuffer((GLint)x, (GLint)y, (GLint)(x + width), (GLint)(y + height),
                    0, 0, (GLint)width, (GLint)height, GL_COLOR_BUFFER_BIT, GL_NEAREST);
            }
            // Core Animation reads the surface from another context: the copy must be on
            // its way to the GPU before the surface is handed over.
            glFlush();
        } else {
            result = -3;
        }
        glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
        glFramebufferTexture2D(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE, 0, 0);
        glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, 0);
    }
    glBindTexture(GL_TEXTURE_RECTANGLE, 0);
    glDeleteTextures(1, &texture);

    // Hands the thread back to a context virglrenderer knows about.
    virgl_renderer_force_ctx_0();
    return result;
}

void *vg_cursor(uint32_t handle, uint32_t *width, uint32_t *height)
{
    return virgl_renderer_get_cursor_data(handle, width, height);
}
