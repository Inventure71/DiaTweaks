#import "RuleRouting.h"
#import "Commands/GroupTabs/GroupTabs.h"

static NSMapTable *DPRulePopupPages;
static NSUInteger DPPopupsInFlight;
static const NSTimeInterval DPExtensionWait = 2;

void DPInstallLittleDiaRulePopup(void) {
    DPRulePopupPages = [NSMapTable weakToWeakObjectsMapTable];
}

void DPLittleDiaTrackRulePopup(id browser, id page) {
    if (DPPopupsInFlight) [DPRulePopupPages setObject:browser forKey:page];
}

static NSWindow *DPRuleMarkerWindow(NSString *marker) {
    for (NSWindow *window in NSApp.windows)
        if (DPIsKind(window, DPDiaPopupWindow) && [window.title isEqualToString:marker]) return window;
    return nil;
}

// The popup starts on an inert URL. Only a popup with our marker and the intended profile gets the link.
static void DPWaitForRulePopup(NSString *marker, NSString *profile, NSRect frame, NSDictionary *stack,
                               NSTimeInterval deadline, void (^ready)(id, NSWindow *), void (^fallback)(void)) {
    NSWindow *markerWindow = DPRuleMarkerWindow(marker);
    BOOL running = DPLittleDiaRuleRoutingActive() && NSProcessInfo.processInfo.systemUptime < deadline;
    for (id page in DPRulePopupPages.keyEnumerator.allObjects) {
        id browser = [DPRulePopupPages objectForKey:page];
        id view = DPValueForKey(page, @"nativeView");
        NSWindow *window = ([view isKindOfClass:NSView.class] ? [view window] : nil) ?: DPBrowserWindow(browser);
        BOOL pageMatches = [DPLittleDiaRulePageAddress(page) isEqualToString:marker];
        if (pageMatches && !window) window = markerWindow;
        if (!DPIsKind(window, DPDiaPopupWindow) || (!pageMatches && (!markerWindow || markerWindow != window))) continue;
        markerWindow = window;
        if (!running) break;
        NSString *destination = DPLittleDiaRuleProfile(browser);
        if (!destination.length) continue;
        if (![profile isEqualToString:destination]) {
            running = NO;
            break;
        }
        if (DPClaimLittleDiaRulePopup(window, page, browser, frame, stack)) {
            DPPopupsInFlight--;
            ready(page, window);
            return;
        }
        running = NO;
        break;
    }
    if (!running) {
        DPPopupsInFlight--;
        if (!DPIsLittleDiaWindow(markerWindow)) [markerWindow performClose:nil];
        fallback();
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 40 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        DPWaitForRulePopup(marker, profile, frame, stack, deadline, ready, fallback);
    });
}

static void DPWaitForRuleExtension(id browser, NSString *profile, NSDictionary *stack, NSTimeInterval startDeadline,
                            void (^ready)(id, NSWindow *), void (^fallback)(void)) {
    if (!DPLittleDiaRuleRoutingActive()) return fallback();
    if (!DPLittleDiaBrowserReady(browser)) {
        if (NSProcessInfo.processInfo.systemUptime >= startDeadline) return fallback();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            DPWaitForRuleExtension(browser, profile, stack, startDeadline, ready, fallback);
        });
        return;
    }
    NSString *marker = [@"about:blank#diatweaks-" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString];
    NSRect frame = DPLittleDiaFrame();
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + DPLittleDiaWait;
    long long until = llround((NSDate.date.timeIntervalSince1970 + DPLittleDiaWait) * 1000);
    NSDictionary *request = @{@"action": @"openRouted", @"url": marker, @"until": @(until),
        @"left": @(llround(NSMinX(frame))), @"top": @(llround(NSMaxY(NSScreen.screens.firstObject.frame) - NSMaxY(frame))),
        @"width": @(llround(NSWidth(frame))), @"height": @(llround(NSHeight(frame)))};
    DPPopupsInFlight++;
    if (!DPSendToLittleDiaInBrowser(request, browser)) {
        DPPopupsInFlight--;
        return fallback();
    }
    // At cold launch the first omnibox event can arrive before the worker listens.
    __block BOOL waiting = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (waiting && DPLittleDiaRuleRoutingActive() && NSProcessInfo.processInfo.systemUptime < deadline)
            DPSendToLittleDiaInBrowser(request, browser);
    });
    DPWaitForRulePopup(marker, profile, frame, stack, deadline, ^(id page, NSWindow *window) {
        waiting = NO;
        ready(page, window);
    }, ^{
        waiting = NO;
        fallback();
    });
}

void DPOpenLittleDiaRulePopup(id browser, NSString *profile, NSDictionary *stack,
                            void (^ready)(id, NSWindow *), void (^fallback)(void)) {
    NSTimeInterval startDeadline = NSProcessInfo.processInfo.systemUptime + DPExtensionWait;
    DPWaitForRuleExtension(browser, profile, stack, startDeadline, ready, fallback);
}
