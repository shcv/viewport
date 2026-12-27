#ifndef VIEWPORT_RUNTIME_H
#define VIEWPORT_RUNTIME_H

/* Optional native adapters, libviewport_runtime. Use with viewport.h.
 * All objects are single-threaded. Live pointers and the specified buffer
 * sizes are required. No ownership passes to the runtime unless stated. */
#include "viewport.h"

#ifdef __cplusplus
extern "C" {
#endif

/* On failure, an operation returns NULL or a negative result. The error
 * belongs to the calling thread and lasts until the next failure. */
const char *vp_runtime_error(void);
uint32_t vp_runtime_version(void);

/* The creator owns the text context until vp_text_free. Font data is
 * copied. A registered family can supply missing characters as fallback. */
VpText *vp_text_new(VpTextTable *table);
int32_t vp_text_add_font(VpText *text, const char *family, const uint8_t *data, size_t len);
void vp_text_free(VpText *text);

/* Draws the app's own content, such as a 3D view, beneath the interface.
 * Implement viewport_runtime::painter::Painter in a Rust crate of your own
 * that depends on viewport-runtime. Build that crate as the one library to
 * link: it also contains the functions declared here. Your crate makes the
 * VpPainter and exports C functions to control it. See examples/painter.
 * The root node fills the page by default. Set its background to
 * "#00000000" and give the parts around your view backgrounds instead.
 * Passing a painter to a window, device or client gives up ownership, even
 * if that call fails. Free only a painter that was never passed on. */
typedef struct VpPainter VpPainter;
void vp_painter_free(VpPainter *);

/* Width and height here are physical pixels. Readback returns tightly
 * packed RGBA8 from the top left. Reuse the device for consecutive frames
 * of one UI. Call reset before changing UI instances. */
typedef struct VpDevice VpDevice;
enum VpBackend { VP_AUTO, VP_VULKAN, VP_GL, VP_METAL, VP_DX12 };
VpDevice *vp_device_new(uint32_t width, uint32_t height, uint32_t backend);
int32_t vp_device_resize(VpDevice *, uint32_t width, uint32_t height);
void vp_device_reset(VpDevice *);
int32_t vp_device_set_painter(VpDevice *, VpPainter *); /* Replaces any earlier one. NULL removes it. */
int32_t vp_device_render(VpDevice *, const VpDrawList *scene);
int32_t vp_device_read(const VpDevice *, uint8_t *out, size_t capacity);
void vp_device_free(VpDevice *);

/* Optional desktop feature. Call on the main thread. The callback receives
 * a layout event on creation and resize, then input events. It writes one
 * VpFrame with the same borrow contract as vp_ui_frame. Return 1 for a
 * handled event, 0 for unhandled, negative to report an application error.
 * The runtime copies the frame before delivering another event. */
typedef struct VpWindow {
    const char *title;
    uint32_t width, height, backend, frame_limit; /* Logical units. 0 uses defaults. */
    VpPainter *painter; /* Optional. */
} VpWindow;
typedef struct VpView {
    float width, height, scale;
} VpView;
typedef int32_t (*VpCallback)(void *user, const VpView *view, const VpEvent *event, VpFrame *out);
int32_t vp_window_run(const VpWindow *, VpCallback, void *user);
/* From any thread: send a layout event soon, such as after a program printed
 * something. Does nothing while no window is open. */
void vp_window_wake(void);

/* Browser factory, supplied by the application. Build with runtime/build-web.sh.
 * Called once per mounted canvas. Fill in update, user and optionally destroy
 * on success, and return zero. The text table (and its context) stay valid
 * until destroy returns. Instances on the same page are independent. */
typedef struct VpClient {
    void *user;
    VpCallback update;
    void (*destroy)(void *user);
    VpPainter *painter; /* Optional. Taken only if vp_web_open succeeds. */
} VpClient;
int32_t vp_web_open(const VpTextTable *text, VpClient *out);

/* Available on desktop and in freestanding browser apps without libc.
 * vp_alloc returns uninitialized storage aligned to 16 bytes, or NULL.
 * Release its result only through vp_free. vp_free(NULL) does nothing. */
void *vp_alloc(size_t bytes);
void vp_free(void *memory);
/* The pixels of a PNG as vp_picture takes them, 4 * width * height bytes, or
 * NULL if it is broken or has more than 64 million of them. Release them with
 * vp_free. */
uint8_t *vp_decode_png(const uint8_t *data, size_t len, uint32_t *width, uint32_t *height);

#ifdef __cplusplus
}
#endif
#endif
