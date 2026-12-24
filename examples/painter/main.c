/* A C program with its own 3D view. The interface is laid out here and the
 * cube is drawn by lib.rs. Build with examples/painter/build.sh. */
#include "viewport_runtime.h"

#ifndef __wasm__
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#endif

typedef struct Cube Cube;
Cube *cube_new(void);
VpPainter *cube_painter(const Cube *);
void cube_set(const Cube *, float x, float y, float width, float height, float angle);
void cube_free(Cube *);

#define COUNT(a) (sizeof(a) / sizeof((a)[0]))
#define BYTES(s) { (const uint8_t *)(s), sizeof(s) - 1 }
#define CHECK(x) do { if (!(x)) return -1; } while (0)

typedef struct App {
    VpUi *ui;
    Cube *cube;
    float angle; /* Degrees. */
    char code[25];
    int ready;
} App;

static int32_t update(void *user, const VpView *view, const VpEvent *event, VpFrame *frame) {
    App *app = (App *)user;
    VpResult result = {0};
    if (app->ready) CHECK(!vp_ui_event(app->ui, event, &result));
    if (result.adjusted == 3) app->angle = result.number;
    if (result.edited == 5) {
        size_t n = result.value.len < sizeof(app->code) ? result.value.len : 0;
        for (size_t i = 0; i < n; ++i) app->code[i] = (char)result.value.ptr[i];
        app->code[n] = 0;
    }
    VpNode nodes[] = {
        {.id = 1, .kind = VP_COLUMN, .gap = 12, .padding_x = 16, .padding_y = 16,
         .background = "#00000000"}, /* Otherwise the page covers the cube. */
        {.id = 2, .parent = 1, .kind = VP_HEADING, .label = "Cube", .size = 19},
        {.id = 3, .parent = 1, .kind = VP_SLIDER, .label = "Angle", .range_max = 90, .range_value = app->angle},
        {.id = 5, .parent = 1, .kind = VP_FIELD, .label = "Passcode", .value = app->code, .flags = VP_SECRET, .max_length = 6},
        {.id = 4, .parent = 1, .kind = VP_SURFACE, .label = "3D view",
         .description = "A cube that turns with the slider", .flex = 1},
    };
    CHECK(!vp_ui_layout(app->ui, nodes, COUNT(nodes), view->width, view->height, view->scale, 0));
    VpRect box;
    CHECK(!vp_ui_bounds(app->ui, 4, &box));
    float k = view->scale;
    cube_set(app->cube, box.x * k, box.y * k, box.width * k, box.height * k, app->angle * .0174533f);
    /* The interface is drawn over the app's own drawing. */
    VpRect label = {8, 6, 200, 20};
    CHECK(!vp_ui_draw(app->ui, 4, label, "#1c3650", "Drawn by the app", 14));
    CHECK(!vp_ui_frame(app->ui, frame));
    app->ready = 1;
    return (int32_t)result.handled;
}

static void destroy(void *user) {
    App *app = (App *)user;
    vp_ui_free(app->ui);
    cube_free(app->cube);
    vp_free(app);
}

int32_t vp_web_open(const VpTextTable *text, VpClient *out) {
    App *app = (App *)vp_alloc(sizeof(App));
    if (!app) return -1;
    *app = (App){.ui = vp_ui_new(VP_ABI_VERSION, text), .cube = cube_new(), .angle = 30};
    if (!app->ui) {
        destroy(app);
        return -1;
    }
    *out = (VpClient){.user = app, .update = update, .destroy = destroy, .painter = cube_painter(app->cube)};
    return 0;
}

#ifndef __wasm__
static const uint8_t *pixel(const uint8_t *rgba, int x, int y) { return rgba + (y * 480 + x) * 4; }

static int check(App *app, VpPainter *painter) {
    VpDevice *device = vp_device_new(480, 400, VP_AUTO);
    CHECK(device && !vp_device_set_painter(device, painter));
    VpView view = {480, 400, 1};
    VpFrame frame;
    VpEvent layout = {.kind = BYTES("layout")}, turn = {.kind = BYTES("adjust"), .target = 3, .x = 75};
    size_t n = 480 * 400 * 4;
    uint8_t *before = (uint8_t *)malloc(n), *after = (uint8_t *)malloc(n);
    CHECK(before && after && update(app, &view, &layout, &frame) == 0);
    CHECK(!vp_device_render(device, &frame.scene) && !vp_device_read(device, before, n));
    VpRect box;
    CHECK(!vp_ui_bounds(app->ui, 4, &box));
    int x = (int)(box.x + box.width / 2), y = (int)(box.y + box.height / 2);
    const uint8_t *middle = pixel(before, x, y), *corner = pixel(before, 470, 390);
    CHECK(middle[0] < 100 && corner[0] == 255 && corner[1] == 255 && corner[2] == 255);
    CHECK(update(app, &view, &turn, &frame) == 1 && app->angle == 75);
    CHECK(!vp_device_render(device, &frame.scene) && !vp_device_read(device, after, n));
    CHECK(memcmp(pixel(before, 0, y), pixel(after, 0, y), 480 * 4));
    /* Resizing, then drawing without a painter. */
    CHECK(!vp_device_resize(device, 240, 200) && !vp_device_render(device, &frame.scene));
    CHECK(!vp_device_resize(device, 480, 400) && !vp_device_set_painter(device, NULL));
    CHECK(!vp_device_render(device, &frame.scene) && !vp_device_read(device, after, n));
    CHECK(pixel(after, x, y)[0] == 255);
    free(before);
    free(after);
    vp_device_free(device);
    puts("PASS  C app with its own 3D view under the interface");
    return 0;
}

int main(int argc, char **argv) {
    VpTextTable table;
    VpText *text = vp_text_new(&table);
    VpClient client = {0};
    if (!text || vp_web_open(&table, &client)) return 1;
    App *app = (App *)client.user;
    int status;
    if (argc == 2 && !strcmp(argv[1], "--check")) {
        status = check(app, client.painter);
    } else {
        VpWindow options = {.title = "Viewport 3D example", .width = 480, .height = 400, .painter = client.painter};
        status = vp_window_run(&options, client.update, client.user);
    }
    if (status < 0) fprintf(stderr, "%s %s\n", vp_ui_error(app->ui), vp_runtime_error());
    client.destroy(client.user);
    vp_text_free(text);
    return status < 0;
}
#endif
