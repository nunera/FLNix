/* LD_PRELOAD shim for wine-fl: X11 details that go wrong under
 * xwayland-satellite, and a pointer that FL forgets to show again.
 */
#define _GNU_SOURCE
#include <X11/Xcursor/Xcursor.h>
#include <X11/Xlib.h>
#include <X11/cursorfont.h>
#include <X11/extensions/shape.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdlib.h>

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

int XDefineCursor(Display *display, Window window, Cursor cursor)
{
    hidden_display = display;
    hidden_window = cursor != None && cursor == empty_cursor ? window : None;
    return define_cursor(display, window, cursor);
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

static void track_button(Display *display, const XButtonEvent *button)
{
    static const unsigned int masks[] = {0, Button1Mask, Button2Mask, Button3Mask};

    if (button->button > Button3) return; /* the wheel */
    if (button->type == ButtonPress)
    {
        if (button->state & BUTTONS) return; /* a second button */
        finish_closing(display);
        pressed_window = button->window;
    }
    else
    {
        released_at = button->time;
        if (!(button->state & BUTTONS & ~masks[button->button])) finish_closing(display);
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
    if (found && event->type == MotionNotify) show_lost_cursor(&event->xmotion);
    return found;
}
