#import "LittleDia.h"

BOOL DPLittleDiaRuleRoutingActive(void);
NSString *DPLittleDiaRuleProfile(id browser);
NSString *DPLittleDiaRulePageAddress(id page);

void DPInstallLittleDiaRulePopup(void);
void DPOpenLittleDiaRulePopup(id browser, NSString *profile, NSDictionary *stack,
                             void (^ready)(id, NSWindow *), void (^fallback)(void));

BOOL DPInstallLittleDiaRuleFocus(void);
void DPBeginLittleDiaRuleFocus(id browser);
void DPEndLittleDiaRuleFocus(id browser, BOOL nativeFallback);
