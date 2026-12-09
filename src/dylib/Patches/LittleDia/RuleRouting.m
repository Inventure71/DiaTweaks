#import "RuleRouting.h"
#import "Commands/GroupTabs/GroupTabs.h"
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <objc/message.h>

static NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *DPExternalLinks;
static NSMapTable *DPWebPagesByNavigation, *DPBrowsersByNavigation;
static const NSTimeInterval DPRouteWait = 5;
static uintptr_t DPExternalCallSite;

BOOL DPLittleDiaRuleRoutingActive(void) {
    return DPExternalLinks && !DPLittleDiaRulePopups.unavailable &&
        DPLittleDia.on && DPLittleDiaFollowRules.on && DPLittleDiaRulePopups.on && NSThread.isMainThread;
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

// Dia's external URL routing and ordinary tab navigation use the same Objective-C selector.
static BOOL DPRuleNavigationIsExternal(void) {
    for (NSNumber *address in NSThread.callStackReturnAddresses)
        if (address.unsignedLongLongValue == DPExternalCallSite) return YES;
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

enum { DPRuleNavigationCall = 9, DPRuleFirstRelease = 11, DPRuleSecondRelease = 13 };

// The external route prepares navigation, calls the Swift wrapper with the selected context,
// then releases the browser and context with the same cleanup function. Mask only BL displacements.
static const struct { uint32_t value, mask; } DPRuleSignature[] = {
    {0xf940067a, 0xffffffff}, {0xaa1a03e8, 0xffffffff}, {0xf9402660, 0xffffffff}, {0xaa1603f4, 0xffffffff},
    {0x94000000, 0xfc000000}, {0x91034268, 0xffffffff}, {0xaa1a03e0, 0xffffffff}, {0xa94a8a61, 0xffffffff},
    {0xaa1703f4, 0xffffffff}, {0x94000000, 0xfc000000}, {0xaa1603e0, 0xffffffff}, {0x94000000, 0xfc000000},
    {0xaa1703e0, 0xffffffff}, {0x94000000, 0xfc000000}, {0xf9403268, 0xffffffff}, {0xf9400508, 0xffffffff},
    {0xaa1a03e0, 0xffffffff}, {0xf9402276, 0xffffffff}, {0xaa1603e1, 0xffffffff}, {0xd63f0100, 0xffffffff},
};

static int64_t DPRuleBranchDestination(const uint32_t *code, NSUInteger index) {
    int64_t displacement = code[index] & 0x03ffffff;
    if (displacement & 0x02000000) displacement -= 0x04000000;
    return (int64_t)index + displacement;
}

static uintptr_t DPFindRuleCallSite(const uint32_t *code, NSUInteger count) {
    const NSUInteger length = sizeof DPRuleSignature / sizeof *DPRuleSignature;
    if (!code || count < length) return 0;
    uintptr_t site = 0;
    for (NSUInteger i = 0; i <= count - length; i++) {
        NSUInteger word = 0;
        while (word < length && (code[i + word] & DPRuleSignature[word].mask) == DPRuleSignature[word].value) word++;
        if (word != length) continue;
        int64_t navigation = DPRuleBranchDestination(code, i + DPRuleNavigationCall);
        if (navigation < 0 || (uint64_t)navigation >= count ||
            DPRuleBranchDestination(code, i + DPRuleFirstRelease) != DPRuleBranchDestination(code, i + DPRuleSecondRelease)) continue;
        if (site) return 0;
        site = (uintptr_t)(code + i + DPRuleNavigationCall + 1);
    }
    return site;
}

static uintptr_t DPRuleCallSite(const struct mach_header_64 *header) {
    if (!header || header->magic != MH_MAGIC_64 || header->filetype != MH_EXECUTE || header->cputype != CPU_TYPE_ARM64) return 0;
    unsigned long size = 0;
    const uint32_t *code = (const uint32_t *)getsectiondata(header, "__TEXT", "__text", &size);
    return DPFindRuleCallSite(code, size / sizeof *code);
}

static BOOL DPInstallRuleHooks(void) {
    Class browser = objc_getClass(DPDiaBrowser);
    Class navigation = objc_getClass(DPDiaNavigationController);
    Class page = objc_getClass(DPDiaWebContents);
    Class delegate = objc_getClass(DPDiaBrowserDelegate);
    SEL create = @selector(createWebContents:), load = @selector(load:initiatorOrigin:);
    if (!class_getInstanceMethod(browser, create) || !class_getInstanceMethod(navigation, load) ||
        !class_getInstanceMethod(browser, @selector(triggerExtensionOmniboxInput:inputText:disposition:)) ||
        !class_getInstanceMethod(page, @selector(navigationController)) ||
        !class_getInstanceMethod(page, @selector(closeWithForegroundCommitTiming:)) ||
        !class_getInstanceMethod(delegate, @selector(browser:didCreateNewWebContents:isActive:)) ||
        !DPInstallLittleDiaRuleFocus()) return NO;
    DPHookClass(browser, create, (IMP)DPRuleBrowser_createWebContents);
    DPHookClass(navigation, load, (IMP)DPRuleNavigation_load);
    return DPIsHooked(browser, create, (IMP)DPRuleBrowser_createWebContents) &&
        DPIsHooked(navigation, load, (IMP)DPRuleNavigation_load);
}

static void DPApplyLittleDiaRuleRouting(DPPatch *patch) {
    patch->progress = patch->on;
    if (!patch->on || patch->unavailable || DPExternalLinks) return;
    DPExternalCallSite = DPRuleCallSite((const struct mach_header_64 *)_dyld_get_image_header(0));
    if (!DPExternalCallSite || !DPInstallRuleHooks()) {
        patch->unavailable = YES;
        patch->on = NO;
        patch->progress = NO;
        return;
    }
    DPWebPagesByNavigation = [NSMapTable weakToWeakObjectsMapTable];
    DPBrowsersByNavigation = [NSMapTable weakToWeakObjectsMapTable];
    DPInstallLittleDiaRulePopup();
    DPExternalLinks = [NSMutableDictionary dictionary];
}

static void DPInstallLittleDiaRuleRouting(void) {
    DPApplyLittleDiaRuleRouting(&DPLittleDiaRulePopups);
}

DP_PATCH(DPLittleDiaRulePopups) {
    .key = @"littleDiaRulePopups",
    .order = 104,
    .title = @"Open in Little Dia",
    .detail = @"Opens external links in Little Dia on your current desktop, using the profile Dia selects.",
    .symbol = @"macwindow.on.rectangle rectangle.on.rectangle",
    .tint = @"systemMintColor",
    .requires = @"littleDiaFollowRules",
    .experimental = YES,
    .classes = DPClasses(DPDiaBrowser, DPDiaWebContents, DPDiaNavigationController, DPDiaBrowserDelegate, DPDiaWindow),
    .install = DPInstallLittleDiaRuleRouting,
    .apply = DPApplyLittleDiaRuleRouting,
};
