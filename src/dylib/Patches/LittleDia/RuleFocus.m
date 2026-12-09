#import "RuleRouting.h"
#import "Commands/GroupTabs/GroupTabs.h"

static NSCountedSet *DPRoutingBrowsers;
static NSHashTable<NSWindow *> *DPDeferredWindows;

// Dia can focus the provisional tab's window before Little Dia claims its popup.
static void DPWindow_makeKeyAndOrderFrontForRule(NSWindow *window, SEL _cmd, id sender) {
    if (DPLittleDiaRuleRoutingActive() && DPRoutingBrowsers.count && !window.isOnActiveSpace) {
        for (id browser in DPRoutingBrowsers) {
            if (DPBrowserWindow(browser) == window) {
                [DPDeferredWindows addObject:window];
                return;
            }
        }
    }
    DPCallOriginal(DPWindow_makeKeyAndOrderFrontForRule, window, sender);
}

void DPBeginLittleDiaRuleFocus(id browser) {
    [DPRoutingBrowsers addObject:browser];
}

void DPEndLittleDiaRuleFocus(id browser, BOOL nativeFallback) {
    [DPRoutingBrowsers removeObject:browser];
    NSWindow *window = DPBrowserWindow(browser);
    if (!window || ![DPDeferredWindows containsObject:window]) return;
    for (id other in DPRoutingBrowsers)
        if (DPBrowserWindow(other) == window) return;
    [DPDeferredWindows removeObject:window];
    if (nativeFallback) [window makeKeyAndOrderFront:nil];
}

BOOL DPInstallLittleDiaRuleFocus(void) {
    DPRoutingBrowsers = [NSCountedSet set];
    DPDeferredWindows = [NSHashTable weakObjectsHashTable];
    DPHook(DPDiaWindow, @selector(makeKeyAndOrderFront:), (IMP)DPWindow_makeKeyAndOrderFrontForRule);
    return DPIsHooked(objc_getClass(DPDiaWindow), @selector(makeKeyAndOrderFront:), (IMP)DPWindow_makeKeyAndOrderFrontForRule);
}
