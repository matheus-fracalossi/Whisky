// Makes full-screen Wine windows selectable in the macOS window-sharing picker.
//
// Wine's Mac driver raises an active window that covers the display above the
// menu bar, or above everything when it captures the displays. The picker only
// offers windows on low levels, so those never get a share button. This keeps
// them on the floating level and hides the menu bar and Dock instead.
//
// winemac.so loads it as a dependency; see patch.py.

#import <AppKit/AppKit.h>
#import <objc/runtime.h>

@interface NSObject (WineWindow)
- (BOOL)isFullscreen;
@end

static NSInteger (*origLevel)(id, SEL, BOOL);
static BOOL (*origFloating)(id, SEL);
static void (*origAdjust)(id, SEL, BOOL);

static NSInteger level(id self, SEL cmd, BOOL active) {
    if (active && [self isFullscreen]) return NSFloatingWindowLevel;
    return origLevel(self, cmd, active);
}

// A topmost window is otherwise pushed above the Dock's level.
static BOOL floating(id self, SEL cmd) {
    return ![self isFullscreen] && origFloating(self, cmd);
}

static void adjust(id self, SEL cmd, BOOL active) {
    origAdjust(self, cmd, active);

    BOOL covered = NO;
    Class wineWindow = objc_getClass("WineWindow");
    for (NSWindow *window in [NSApp windows]) {
        if ([window isKindOfClass:wineWindow] && window.visible && !window.miniaturized &&
            window.onActiveSpace && [(id)window isFullscreen]) {
            covered = YES;
            break;
        }
    }
    const NSApplicationPresentationOptions hide =
        NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
    NSApplicationPresentationOptions current = NSApp.presentationOptions;
    // Native full screen manages these itself and rejects other combinations.
    if (current & NSApplicationPresentationFullScreen) return;
    NSApplicationPresentationOptions wanted = covered ? hide : NSApplicationPresentationDefault;
    if (current != wanted) NSApp.presentationOptions = wanted;
}

// Captured displays cover the picker, so never capture for full screen.
static void noCapture(id self, SEL cmd) {}

__attribute__((constructor)) static void install(void) {
    Class window = objc_getClass("WineWindow");
    Class controller = objc_getClass("WineApplicationController");
    Method l = class_getInstanceMethod(window, @selector(minimumLevelForActive:));
    Method f = class_getInstanceMethod(window, @selector(floating));
    Method s = class_getInstanceMethod(window, @selector(isFullscreen));
    Method a = class_getInstanceMethod(controller, @selector(adjustWindowLevels:));
    Method u = class_getInstanceMethod(controller, @selector(updateFullscreenWindows));
    // All or nothing: a driver that changed shape keeps its own behaviour.
    if (!l || !f || !s || !a || !u) {
        fprintf(stderr, "winemacfs: unknown Mac driver, not installed\n");
        return;
    }
    origLevel = (void *)method_setImplementation(l, (IMP)level);
    origFloating = (void *)method_setImplementation(f, (IMP)floating);
    origAdjust = (void *)method_setImplementation(a, (IMP)adjust);
    method_setImplementation(u, (IMP)noCapture);
}
