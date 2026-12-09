#import "RuleRouting.h"
#import "Commands/GroupTabs/GroupTabs.h"
#import <mach-o/dyld.h>
#import <objc/message.h>

static NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *DPExternalLinks;
static NSMapTable *DPWebPagesByNavigation, *DPBrowsersByNavigation;
static const NSTimeInterval DPRouteWait = 5;

BOOL DPLittleDiaRuleRoutingActive(void) {
    return DPExternalLinks && DPLittleDia.on && DPLittleDiaFollowRules.on && NSThread.isMainThread;
}

static void DPForgetExternalLink(NSString *address, NSDictionary *entry) {
    NSMutableArray<NSDictionary *> *pending = DPExternalLinks[address];
    [pending removeObjectIdenticalTo:entry];
    if (!pending.count) [DPExternalLinks removeObjectForKey:address];
}

static NSDictionary *DPNextExternalLink(NSString *address) {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    for (NSDictionary *entry in DPExternalLinks[address])
        if (now < [entry[@"deadline"] doubleValue]) return entry;
    return nil;
}

void DPLittleDiaTrackExternalLinks(NSArray<NSURL *> *urls) {
    if (!DPLittleDiaRuleRoutingActive()) return;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + DPRouteWait;
    NSDictionary *stack = DPNoteStackForLink() ?: @{};
    for (NSURL *url in urls) {
        NSString *address = url.absoluteString;
        if (!address.length) continue;
        NSMutableArray<NSDictionary *> *pending = DPExternalLinks[address];
        if (!pending) DPExternalLinks[address] = pending = [NSMutableArray array];
        NSDictionary *entry = @{@"deadline": @(deadline), @"stack": stack};
        [pending addObject:entry];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, DPRouteWait * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            DPForgetExternalLink(address, entry);
        });
    }
}

static id DPRuleBrowser_createWebContents(id self, SEL _cmd, id configuration) {
    id page = DPCallOriginal(DPRuleBrowser_createWebContents, self, configuration);
    if (DPLittleDiaRuleRoutingActive() && DPExternalLinks.count) {
        id navigation = DPValueForKey(page, @"navigationController");
        if (navigation) {
            [DPWebPagesByNavigation setObject:page forKey:navigation];
            [DPBrowsersByNavigation setObject:self forKey:navigation];
        }
    }
    return page;
}

NSString *DPLittleDiaRuleProfile(id browser) {
    id identifier = DPValueForKey(DPValueForKey(browser, @"context"), @"id");
    if (![identifier respondsToSelector:@selector(isIncognito)] || DPMsgBool(identifier, @selector(isIncognito))) return nil;
    return DPText(DPValueForKey(identifier, @"directoryBasename"));
}

NSString *DPLittleDiaRulePageAddress(id page) {
    id url = [page respondsToSelector:@selector(url)] ? DPMsg(page, @selector(url)) : nil;
    return [url isKindOfClass:NSURL.class] ? [url absoluteString] : DPText(url);
}

// Dia 1.60.1 uses this call site after its asynchronous external URL routing completes.
// The first navigation of an ordinary new tab uses the same Objective-C selector.
static BOOL DPRuleNavigationIsExternal(void) {
    uintptr_t site = (uintptr_t)_dyld_get_image_header(0) + 0x61a3500;
    for (NSNumber *address in NSThread.callStackReturnAddresses)
        if (address.unsignedLongLongValue == site) return YES;
    return NO;
}

static id DPRuleNavigation_load(id self, SEL _cmd, NSURL *url, NSURL *origin) {
    NSString *address = url.absoluteString;
    NSDictionary *entry = !origin && DPLittleDiaRuleRoutingActive() && address ? DPNextExternalLink(address) : nil;
    id page = entry ? [DPWebPagesByNavigation objectForKey:self] : nil;
    id browser = page ? [DPBrowsersByNavigation objectForKey:self] : nil;
    NSString *profile = browser ? DPLittleDiaRuleProfile(browser) : nil;
    if (!profile.length || !DPRuleNavigationIsExternal())
        return DPCallOriginal(DPRuleNavigation_load, self, url, origin);

    DPForgetExternalLink(address, entry);
    DPBeginLittleDiaRuleFocus(browser);
    __weak id originalPage = page, originalNavigation = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL (^stillBlank)(void) = ^BOOL{
            NSString *location = DPLittleDiaRulePageAddress(originalPage);
            return originalPage && (!location.length || [location isEqualToString:@"about:blank"]);
        };
        if (!stillBlank()) return DPEndLittleDiaRuleFocus(browser, NO);
        void (^fallback)(void) = ^{
            id navigation = originalNavigation;
            BOOL opensNativeTab = navigation && stillBlank();
            if (opensNativeTab) (void)DPCallOriginal(DPRuleNavigation_load, navigation, url, origin);
            DPEndLittleDiaRuleFocus(browser, opensNativeTab);
        };
        DPOpenLittleDiaRulePopup(browser, profile, entry[@"stack"], ^(id popupPage, NSWindow *window) {
            id navigation = DPValueForKey(popupPage, @"navigationController");
            if (![navigation respondsToSelector:_cmd] || !stillBlank()) {
                [window performClose:nil];
                return fallback();
            }
            ((id (*)(id, SEL, NSURL *, NSURL *))objc_msgSend)(navigation, _cmd, url, nil);
            SEL close = @selector(closeWithForegroundCommitTiming:);
            id source = originalPage;
            if ([source respondsToSelector:close]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(source, close, 0);
            DPEndLittleDiaRuleFocus(browser, NO);
        }, fallback);
    });
    return nil;
}

void DPInstallLittleDiaRuleRouting(void) {
    // Unknown builds stay on Dia's own routing path until the external call site is verified.
    const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!header || header->magic != MH_MAGIC_64) return;
    const struct load_command *command = (const struct load_command *)(header + 1);
    for (uint32_t index = 0; index < header->ncmds; index++) {
        if (command->cmd == LC_UUID) {
            const uint8_t expected[] = {0x84, 0x7a, 0x5c, 0x59, 0x4a, 0x95, 0x34, 0xbd, 0xa1, 0x93, 0x03, 0x76, 0x42, 0x7b, 0xba, 0x31};
            if (memcmp(((const struct uuid_command *)command)->uuid, expected, sizeof(expected))) return;
            DPExternalLinks = [NSMutableDictionary dictionary];
            DPWebPagesByNavigation = [NSMapTable weakToWeakObjectsMapTable];
            DPBrowsersByNavigation = [NSMapTable weakToWeakObjectsMapTable];
            DPInstallLittleDiaRulePopup();
            DPInstallLittleDiaRuleFocus();
            DPHook(DPDiaBrowser, @selector(createWebContents:), (IMP)DPRuleBrowser_createWebContents);
            DPHook(DPDiaNavigationController, @selector(load:initiatorOrigin:), (IMP)DPRuleNavigation_load);
            return;
        }
        command = (const struct load_command *)((const char *)command + command->cmdsize);
    }
}
