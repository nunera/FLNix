/* LD_PRELOAD shim for wine-fl: X11 details that go wrong under
 * xwayland-satellite, and a pointer that FL forgets to show again.
 */
#define _GNU_SOURCE
#include <X11/Xcursor/Xcursor.h>
#include <X11/Xlib.h>
#include <X11/cursorfont.h>
#include <X11/extensions/XInput2.h>
#include <X11/extensions/shape.h>
#include <dlfcn.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>

/* Wine turns the fully transparent pixels of a layered window into an X
 * bounding shape. XWayland cannot pass that shape to the compositor and draws
 * the cut-out black. The window already has an alpha channel, so dropping the
 * shape leaves it transparent (FL's splash, drag labels).
 */
typedef void (*combine_mask_fn)(Display *, Window, int, int, int, Pixmap, int);

void XShapeCombineMask(Display *display, Window window, int kind, int x, int y,
                       Pixmap mask, int op)
{
    static combine_mask_fn next;
    XWindowAttributes attributes;

    if (!next) next = (combine_mask_fn)dlsym(RTLD_NEXT, "XShapeCombineMask");
    if (kind == ShapeBounding && mask != None &&
        XGetWindowAttributes(display, window, &attributes) && attributes.depth == 32)
    {
        x = y = 0;
        mask = None;
        op = ShapeSet;
    }
    if (next) next(display, window, kind, x, y, mask, op);
}

/* FL draws its pointers for the screen's DPI. xwayland-satellite scales
 * windows back down but not pointers, so at scale 2 they show twice as large.
 * Shrink them by the whole-number part of the scale it reports as Xft.dpi.
 */
typedef Cursor (*load_cursor_fn)(Display *, const XcursorImage *);

static int cursor_divisor(Display *display)
{
    const char *dpi = XGetDefault(display, "Xft", "dpi");
    int scale = dpi ? atoi(dpi) / 96 : 1;
    return scale > 1 ? scale : 1;
}

Cursor XcursorImageLoadCursor(Display *display, const XcursorImage *image)
{
    static load_cursor_fn next;
    XcursorImage small = *image;
    int div = cursor_divisor(display);
    Cursor cursor;

    if (!next)
    {
        /* Wine opens libXcursor privately, out of RTLD_NEXT's reach. */
        void *lib = dlopen("libXcursor.so.1", RTLD_LAZY | RTLD_NOLOAD);
        if (lib) next = (load_cursor_fn)dlsym(lib, "XcursorImageLoadCursor");
        if (!next) return None;
    }
    if (div == 1 || image->width < (XcursorDim)div || image->height < (XcursorDim)div)
        return next(display, image);

    small.width = image->width / div;
    small.height = image->height / div;
    small.size = image->size / div;
    small.xhot = image->xhot / div;
    small.yhot = image->yhot / div;
    small.pixels = malloc(small.width * small.height * sizeof(*small.pixels));
    if (!small.pixels) return next(display, image);

    /* Pixels are premultiplied, so a plain average is correct. */
    for (XcursorDim y = 0; y < small.height; y++)
        for (XcursorDim x = 0; x < small.width; x++)
        {
            uint32_t sum[4] = {0}, out = 0;
            for (int dy = 0; dy < div; dy++)
                for (int dx = 0; dx < div; dx++)
                {
                    XcursorPixel p = image->pixels[(y * div + dy) * image->width + x * div + dx];
                    for (int c = 0; c < 4; c++) sum[c] += (p >> (8 * c)) & 0xff;
                }
            for (int c = 0; c < 4; c++) out |= (sum[c] / (div * div)) << (8 * c);
            small.pixels[y * small.width + x] = out;
        }

    cursor = next(display, &small);
    free(small.pixels);
    return cursor;
}

/* FL hides the pointer while a slider or knob is dragged and jumps it to the
 * other side at the edge of the screen. When the button is released right
 * after such a jump, FL never shows it again. A hidden pointer that moves with
 * no button held gets a plain arrow; Wine replaces it once FL sets a pointer.
 */
#define BUTTONS (Button1Mask | Button2Mask | Button3Mask)
#define SHOW_DELAY_MS 100 /* FL normally shows the pointer right after release */

typedef Cursor (*pixmap_cursor_fn)(Display *, Pixmap, Pixmap, XColor *, XColor *,
                                   unsigned int, unsigned int);
typedef int (*define_cursor_fn)(Display *, Window, Cursor);
typedef Bool (*check_event_fn)(Display *, XEvent *, Bool (*)(Display *, XEvent *, XPointer),
                               XPointer);

static _Atomic(Cursor) empty_cursor;
static _Atomic(Display *) hidden_display; /* Wine's shared, locked connection */
static _Atomic(Window) hidden_window;     /* None while the pointer shows */
static _Atomic(Time) released_at;

static uint32_t now_ms(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec * 1000u + now.tv_nsec / 1000000;
}

Cursor XCreatePixmapCursor(Display *display, Pixmap source, Pixmap mask, XColor *fg,
                           XColor *bg, unsigned int x, unsigned int y)
{
    static pixmap_cursor_fn next;
    Cursor cursor;

    if (!next) next = (pixmap_cursor_fn)dlsym(RTLD_NEXT, "XCreatePixmapCursor");
    cursor = next(display, source, mask, fg, bg, x, y);
    /* Only Wine's invisible pointer uses one bitmap for both. */
    if (source == mask) empty_cursor = cursor;
    return cursor;
}

static int define_cursor(Display *display, Window window, Cursor cursor)
{
    static define_cursor_fn next;
    if (!next) next = (define_cursor_fn)dlsym(RTLD_NEXT, "XDefineCursor");
    return next(display, window, cursor);
}

/* FL 2026 sets the standard arrow and then its own pointer on every mouse move.
 * XWayland changes the pointer once per frame, so the arrow stays up for one and
 * the pointer flickers. Once a pointer has been replaced at once by the one
 * before it, hold it back the next time and drop it if that happens again.
 */
#define FLASH_MS 5 /* replaced within this time: it was a flash */
#define HOLD_MS 20 /* still wanted after this time: show it */

static pthread_mutex_t pointer_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pointer_held = PTHREAD_COND_INITIALIZER;
static struct
{
    Display *display;
    Window window;
    Cursor shown, previous;
    Cursor flash; /* the pointer to hold back */
    uint32_t changed_at;
    Bool held;
} pointer;

static void change_pointer(Cursor cursor)
{
    pointer.previous = pointer.shown;
    pointer.shown = cursor;
    pointer.changed_at = now_ms();
}

/* Shows a pointer that was held back and not replaced: it was meant to stay.
 * Wine may not look at X again until the pointer moves, so this needs a thread.
 */
static void *hold_timer(void *unused)
{
    const struct timespec wait = {0, HOLD_MS * 1000000};

    (void)unused;
    pthread_mutex_lock(&pointer_lock);
    for (;;)
    {
        while (!pointer.held) pthread_cond_wait(&pointer_held, &pointer_lock);
        pthread_mutex_unlock(&pointer_lock);
        nanosleep(&wait, NULL);
        pthread_mutex_lock(&pointer_lock);
        if (!pointer.held || now_ms() - pointer.changed_at < HOLD_MS) continue;
        pointer.held = False;
        change_pointer(pointer.flash);
        pointer.flash = None;
        define_cursor(pointer.display, pointer.window, pointer.shown);
        XFlush(pointer.display);
    }
    return NULL;
}

static Bool start_hold_timer(void)
{
    static Bool started;
    pthread_t thread;
    sigset_t all, old;

    if (started) return True;
    /* Wine's signal handlers only work on Wine's own threads. */
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &old);
    if (!pthread_create(&thread, NULL, hold_timer, NULL))
    {
        pthread_detach(thread);
        started = True;
    }
    pthread_sigmask(SIG_SETMASK, &old, NULL);
    return started;
}

/* Whether the server should be told about a new pointer. */
static Bool pointer_wanted(Display *display, Window window, Cursor cursor)
{
    if (window != pointer.window)
    {
        /* The old window may be gone, so forget what was held back for it. */
        pointer.held = False;
        pointer.display = display;
        pointer.window = window;
        pointer.shown = pointer.flash = None;
        change_pointer(cursor);
        return True;
    }
    if (pointer.held)
    {
        if (cursor == pointer.flash) return False;
        pointer.held = False;
        if (cursor == pointer.shown) return False;
    }
    else if (cursor != None && cursor == pointer.flash && cursor != pointer.shown &&
             start_hold_timer())
    {
        pointer.changed_at = now_ms();
        pointer.held = True;
        pthread_cond_signal(&pointer_held);
        return False;
    }
    if (cursor == pointer.shown) return True;
    if (cursor == pointer.previous && now_ms() - pointer.changed_at < FLASH_MS)
        pointer.flash = pointer.shown;
    change_pointer(cursor);
    return True;
}

int XDefineCursor(Display *display, Window window, Cursor cursor)
{
    int ret = True;

    hidden_display = display;
    hidden_window = cursor != None && cursor == empty_cursor ? window : None;
    pthread_mutex_lock(&pointer_lock);
    if (pointer_wanted(display, window, cursor)) ret = define_cursor(display, window, cursor);
    pthread_mutex_unlock(&pointer_lock);
    return ret;
}

static void show_lost_cursor(const XMotionEvent *motion)
{
    static _Atomic(Cursor) arrow;
    Display *display = hidden_display;
    Window window = hidden_window;

    if (window == None || (motion->state & BUTTONS)) return;
    if ((uint32_t)(motion->time - released_at) < SHOW_DELAY_MS) return;
    if (arrow == None) arrow = XCreateFontCursor(display, XC_left_ptr);
    define_cursor(display, window, arrow);
    XFlush(display);
    hidden_window = None;
}

/* FL closes its plugin picker as soon as a plugin is dragged out of it. A
 * Wayland drag belongs to the window it started in, so closing that window
 * releases the button and drops the plugin on the spot. Shrink the window to
 * one pixel and close it for real when the button is released. Only the thread
 * that owns the window and reads its events gets here.
 */
typedef int (*window_fn)(Display *, Window);
typedef Status (*withdraw_fn)(Display *, Window, int);

static __thread Window pressed_window; /* where the held button went down */
static __thread struct
{
    Window window; /* None when nothing waits */
    int screen;
    unsigned int width, height;
    Bool destroy;
} closing;

static void withdraw_window(Display *display, Window window, int screen)
{
    static withdraw_fn next;
    if (!next) next = (withdraw_fn)dlsym(RTLD_NEXT, "XWithdrawWindow");
    next(display, window, screen);
}

static int destroy_window(Display *display, Window window)
{
    static window_fn next;
    if (!next) next = (window_fn)dlsym(RTLD_NEXT, "XDestroyWindow");
    return next(display, window);
}

static void finish_closing(Display *display)
{
    Window window = closing.window;

    pressed_window = None;
    if (window == None) return;
    closing.window = None;
    if (closing.destroy) destroy_window(display, window);
    else
    {
        withdraw_window(display, window, closing.screen);
        XResizeWindow(display, window, closing.width, closing.height);
    }
    XFlush(display);
}

Status XWithdrawWindow(Display *display, Window window, int screen)
{
    XWindowAttributes attributes;

    if (window == None || window != pressed_window ||
        !XGetWindowAttributes(display, window, &attributes))
    {
        withdraw_window(display, window, screen);
        return True;
    }
    closing.window = window;
    closing.screen = screen;
    closing.width = attributes.width;
    closing.height = attributes.height;
    closing.destroy = False;
    XResizeWindow(display, window, 1, 1);
    XFlush(display);
    return True;
}

int XDestroyWindow(Display *display, Window window)
{
    if (window == None || window != closing.window) return destroy_window(display, window);
    closing.destroy = True;
    return True;
}

/* The window is wanted again before the button was released. */
int XMapWindow(Display *display, Window window)
{
    static window_fn next;
    if (!next) next = (window_fn)dlsym(RTLD_NEXT, "XMapWindow");
    if (window != None && window == closing.window)
    {
        closing.window = None;
        XResizeWindow(display, window, closing.width, closing.height);
    }
    return next(display, window);
}

/* A window that follows the pointer runs away from it. The compositor reports
 * the pointer relative to the window it was pressed in, and XWayland adds the
 * window's position. After a move XWayland uses the new position at once while
 * the compositor still measures from the old one, so the move counts twice.
 *
 * Raw motion does not depend on any window. Once the pressed window has moved,
 * the pointer is where it was pressed plus the raw motion since.
 */
static __thread struct
{
    Display *raw; /* a connection of its own, for raw motion only */
    int opcode;
    double scale; /* raw motion is in logical pixels */
    int source;   /* the last device seen, and whether it reports steps */
    Bool relative;
    Window window;
    Bool moved;
    int start_x, start_y; /* the window's position when pressed */
    double x, y;          /* the pointer's position */
} drag;

static void select_raw_motion(Bool on)
{
    unsigned char bits[XIMaskLen(XI_RawMotion)] = {0};
    XIEventMask mask = {XIAllMasterDevices, sizeof(bits), bits};

    if (on) XISetMask(bits, XI_RawMotion);
    XISelectEvents(drag.raw, DefaultRootWindow(drag.raw), &mask, 1);
    XSync(drag.raw, !on);
}

static Bool open_raw_motion(Display *display)
{
    const char *dpi = XGetDefault(display, "Xft", "dpi");
    int event, error, major = 2, minor = 2;

    if (drag.raw) return True;
    if (!(drag.raw = XOpenDisplay(DisplayString(display)))) return False;
    if (!XQueryExtension(drag.raw, "XInputExtension", &drag.opcode, &event, &error) ||
        XIQueryVersion(drag.raw, &major, &minor) != Success)
    {
        XCloseDisplay(drag.raw);
        drag.raw = NULL;
        return False;
    }
    drag.scale = dpi ? atof(dpi) / 96 : 1;
    return True;
}

static double clamp(double value, int size)
{
    return value < 0 ? 0 : value > size - 1 ? size - 1 : value;
}

/* XWayland also has a device that reports positions instead of steps. */
static Bool reports_steps(int source)
{
    XIDeviceInfo *device;
    int count;

    if (source == drag.source) return drag.relative;
    drag.source = source;
    drag.relative = False;
    if (!(device = XIQueryDevice(drag.raw, source, &count))) return False;
    for (int i = 0; count && i < device->num_classes; i++)
    {
        const XIValuatorClassInfo *axis = (const XIValuatorClassInfo *)device->classes[i];
        if (axis->type == XIValuatorClass && axis->number == 0)
            drag.relative = axis->mode == XIModeRelative;
    }
    XIFreeDeviceInfo(device);
    return drag.relative;
}

static void follow_raw_motion(void)
{
    int screen = DefaultScreen(drag.raw);
    XEvent event;

    while (XPending(drag.raw))
    {
        XNextEvent(drag.raw, &event);
        if (event.type != GenericEvent || event.xcookie.extension != drag.opcode ||
            !XGetEventData(drag.raw, &event.xcookie))
            continue;
        if (event.xcookie.evtype == XI_RawMotion &&
            reports_steps(((XIRawEvent *)event.xcookie.data)->sourceid))
        {
            const XIRawEvent *raw = event.xcookie.data;
            const double *value = raw->valuators.values;
            int bits = raw->valuators.mask_len * 8;

            if (bits > 0 && XIMaskIsSet(raw->valuators.mask, 0)) drag.x += *value++ * drag.scale;
            if (bits > 1 && XIMaskIsSet(raw->valuators.mask, 1)) drag.y += *value++ * drag.scale;
            /* The pointer stops at the edge of the screen. */
            drag.x = clamp(drag.x, DisplayWidth(drag.raw, screen));
            drag.y = clamp(drag.y, DisplayHeight(drag.raw, screen));
        }
        XFreeEventData(drag.raw, &event.xcookie);
    }
}

static void begin_drag(Display *display, const XButtonEvent *button)
{
    if (!open_raw_motion(display)) return;
    drag.window = button->window;
    drag.moved = False;
    drag.start_x = button->x_root - button->x;
    drag.start_y = button->y_root - button->y;
    drag.x = button->x_root;
    drag.y = button->y_root;
    select_raw_motion(True);
}

static void drag_configure(const XConfigureEvent *configure)
{
    if (drag.window != None && configure->window == drag.window && !configure->send_event &&
        (configure->x != drag.start_x || configure->y != drag.start_y))
        drag.moved = True;
}

static void drag_motion(XMotionEvent *motion)
{
    if (drag.window == None || motion->window != drag.window) return;
    follow_raw_motion();
    if (!drag.moved) return;
    motion->x_root = drag.x;
    motion->y_root = drag.y;
}

static void end_drag(XButtonEvent *button)
{
    if (drag.window == None) return;
    follow_raw_motion();
    if (drag.moved && button->window == drag.window)
    {
        button->x_root = drag.x;
        button->y_root = drag.y;
    }
    drag.window = None;
    select_raw_motion(False);
}

Bool XQueryPointer(Display *display, Window window, Window *root, Window *child, int *root_x,
                   int *root_y, int *x, int *y, unsigned int *mask)
{
    static Bool (*next)(Display *, Window, Window *, Window *, int *, int *, int *, int *,
                        unsigned int *);
    Bool ret;

    if (!next) next = dlsym(RTLD_NEXT, "XQueryPointer");
    ret = next(display, window, root, child, root_x, root_y, x, y, mask);
    if (ret && drag.window != None && drag.moved && window == *root)
    {
        *root_x = *x = drag.x;
        *root_y = *y = drag.y;
    }
    return ret;
}

static void track_button(Display *display, XButtonEvent *button)
{
    static const unsigned int masks[] = {0, Button1Mask, Button2Mask, Button3Mask};

    if (button->button > Button3) return; /* the wheel */
    if (button->type == ButtonPress)
    {
        if (button->state & BUTTONS) return; /* a second button */
        finish_closing(display);
        pressed_window = button->window;
        begin_drag(display, button);
    }
    else
    {
        released_at = button->time;
        if (button->state & BUTTONS & ~masks[button->button]) return;
        end_drag(button);
        finish_closing(display);
    }
}

Bool XCheckIfEvent(Display *display, XEvent *event,
                   Bool (*predicate)(Display *, XEvent *, XPointer), XPointer arg)
{
    static check_event_fn next;
    Bool found;

    if (!next) next = (check_event_fn)dlsym(RTLD_NEXT, "XCheckIfEvent");
    found = next(display, event, predicate, arg);
    if (found && (event->type == ButtonPress || event->type == ButtonRelease))
        track_button(display, &event->xbutton);
    if (found && event->type == ConfigureNotify) drag_configure(&event->xconfigure);
    if (found && event->type == MotionNotify)
    {
        drag_motion(&event->xmotion);
        show_lost_cursor(&event->xmotion);
    }
    return found;
}
