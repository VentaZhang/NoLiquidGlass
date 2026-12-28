//
//  Tweak.xm
//  NoLiquidGlassDark v2.0.0
//
//  Features:
//  1. Always-on Liquid Glass blacklist (from NoLiquidGlass):
//     Blocks NSUserDefaults & CFPreferences reads of:
//       - com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck
//       - com.apple.SwiftUI.IgnoreSolariumOptOut
//  2. No UITabBar / Liquid Glass / ScrollEdgeEffect hooks (all stripped).
//  3. 3-state Dark Mode (Off / Schedule / Force Dark) + 3-finger long-press settings panel:
//     - Default: Off (zero Dark Mode hook overhead when disabled)
//     - Schedule: Default 06:00 Light, 17:30 Dark (24h UIDatePicker), single-shot transition timer
//     - Force Dark: Always apply dark adaptation regardless of app Info.plist or system setting
//

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

// MARK: - Part 1: NoLiquidGlass Always-On Blacklist

static BOOL NLGIsBlockedKey(NSString *key) {
    return [key isEqualToString:@"com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck"]
        || [key isEqualToString:@"com.apple.SwiftUI.IgnoreSolariumOptOut"];
}

static BOOL NLGIsBlockedCFKey(CFStringRef key) {
    if (!key) return NO;
    return CFStringCompare(key, CFSTR("com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck"), 0) == kCFCompareEqualTo
        || CFStringCompare(key, CFSTR("com.apple.SwiftUI.IgnoreSolariumOptOut"), 0) == kCFCompareEqualTo;
}

%group BlockGlassGroup

%hook NSUserDefaults

- (BOOL)boolForKey:(NSString *)defaultName {
    if (NLGIsBlockedKey(defaultName)) return NO;
    return %orig;
}

- (id)objectForKey:(NSString *)defaultName {
    if (NLGIsBlockedKey(defaultName)) return @NO;
    return %orig;
}

- (id)valueForKey:(NSString *)key {
    if (NLGIsBlockedKey(key)) return @NO;
    return %orig;
}

%end

%hookf(CFPropertyListRef, CFPreferencesCopyAppValue, CFStringRef key, CFStringRef applicationID) {
    if (NLGIsBlockedCFKey(key)) {
        return (CFPropertyListRef)CFRetain(kCFBooleanFalse);
    }
    return %orig(key, applicationID);
}

%hookf(CFPropertyListRef, CFPreferencesCopyValue, CFStringRef key, CFStringRef applicationID, CFStringRef userName, CFStringRef hostName) {
    if (NLGIsBlockedCFKey(key)) {
        return (CFPropertyListRef)CFRetain(kCFBooleanFalse);
    }
    return %orig(key, applicationID, userName, hostName);
}

%hookf(Boolean, CFPreferencesGetAppBooleanValue, CFStringRef key, CFStringRef applicationID, Boolean *keyExistsAndHasValidFormat) {
    if (NLGIsBlockedCFKey(key)) {
        if (keyExistsAndHasValidFormat) *keyExistsAndHasValidFormat = true;
        return false;
    }
    return %orig(key, applicationID, keyExistsAndHasValidFormat);
}

%hookf(CFDictionaryRef, CFPreferencesCopyMultiple, CFArrayRef keysToFetch, CFStringRef applicationID, CFStringRef userName, CFStringRef hostName) {
    CFDictionaryRef result = %orig(keysToFetch, applicationID, userName, hostName);
    if (!result || !keysToFetch) return result;
    BOOL hasBlocked = NO;
    CFIndex count = CFArrayGetCount(keysToFetch);
    for (CFIndex i = 0; i < count; i++) {
        CFTypeRef k = CFArrayGetValueAtIndex(keysToFetch, i);
        if (k && CFGetTypeID(k) == CFStringGetTypeID() && NLGIsBlockedCFKey((CFStringRef)k)) {
            hasBlocked = YES;
            break;
        }
    }
    if (!hasBlocked) return result;
    CFMutableDictionaryRef mutableDict = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, result);
    CFRelease(result);
    CFDictionarySetValue(mutableDict, CFSTR("com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck"), kCFBooleanFalse);
    CFDictionarySetValue(mutableDict, CFSTR("com.apple.SwiftUI.IgnoreSolariumOptOut"), kCFBooleanFalse);
    return mutableDict;
}

%end

// MARK: - Part 2: Constants & Preferences (3-State Dark Mode)

typedef NS_ENUM(NSInteger, NLGDDarkMode) {
    NLGDDarkModeOff = 0,
    NLGDDarkModeSchedule = 1,
    NLGDDarkModeForce = 2
};

static const NSInteger kNLGDDefaultLightStartMinutes = 6 * 60;       // 06:00
static const NSInteger kNLGDDefaultDarkStartMinutes = 17 * 60 + 30;  // 17:30

static NSString * const kNLGDKeyDarkMode = @"NoLiquidGlassDark.darkMode";
static NSString * const kNLGDKeyLightStartMinutes = @"NoLiquidGlassDark.lightStartMinutes";
static NSString * const kNLGDKeyDarkStartMinutes = @"NoLiquidGlassDark.darkStartMinutes";
static NSString * const kNLGDPreferencesChangedNotification = @"NoLiquidGlassDarkPreferencesChangedNotification";

// Associated Object Keys
static const void *kNLGDGestureInstalledKey = &kNLGDGestureInstalledKey;
static const void *kNLGDOrigBgColorKey = &kNLGDOrigBgColorKey;
static const void *kNLGDOrigTextColorKey = &kNLGDOrigTextColorKey;
static const void *kNLGDOrigUserInterfaceStyleKey = &kNLGDOrigUserInterfaceStyleKey;
static const void *kNLGDWebScriptInstalledKey = &kNLGDWebScriptInstalledKey;
static const void *kNLGDInsideSettingsKey = &kNLGDInsideSettingsKey;

// Thread-local re-entrancy guard
static NSString * const kNLGDApplyingDarkKey = @"kNLGDApplyingDarkKey";

// In-memory cached preferences (lazy-loaded, never inside %ctor)
static NLGDDarkMode gNLGDDarkMode = NLGDDarkModeOff;
static NSInteger gNLGDLightStartMinutes = kNLGDDefaultLightStartMinutes;
static NSInteger gNLGDDarkStartMinutes = kNLGDDefaultDarkStartMinutes;
static BOOL gNLGDRefreshScheduled = NO;
static BOOL gNLGDDarkGroupInited = NO;
static NSTimer *gNLGDScheduleTimer = nil;

// Forward declarations
static void NLGDEnsurePrefsLoaded(void);
static NLGDDarkMode NLGDGetDarkMode(void);
static NSInteger NLGDGetLightStartMinutes(void);
static NSInteger NLGDGetDarkStartMinutes(void);
static BOOL NLGDIsDarkModeFeatureEnabled(void);
static BOOL NLGDShouldApplyDarkNow(void);
static void NLGDSetDarkMode(NLGDDarkMode mode);
static void NLGDSetLightStartMinutes(NSInteger minutes);
static void NLGDSetDarkStartMinutes(NSInteger minutes);
static void NLGDResetPreferences(void);
static void NLGDUpdateScheduleTimer(void);
static void NLGDApplyDarkToView(UIView *view);
static void NLGDRestoreDarkOnView(UIView *view);
static void NLGDApplyDarkCSSToWebView(WKWebView *webView, BOOL allowRemoveWhenOff);
static void NLGDRefreshViewTree(UIView *view, NSInteger depth);
static void NLGDScheduleRefreshAllWindows(void);
static void NLGDInitDarkGroupIfNeeded(void);

static NSInteger NLGDClampMinutes(NSInteger minutes) {
    if (minutes < 0 || minutes >= 24 * 60) {
        return 0;
    }
    return minutes;
}

static void NLGDEnsurePrefsLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @try {
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            NSDictionary *registered = @{
                kNLGDKeyDarkMode: @(NLGDDarkModeOff),
                kNLGDKeyLightStartMinutes: @(kNLGDDefaultLightStartMinutes),
                kNLGDKeyDarkStartMinutes: @(kNLGDDefaultDarkStartMinutes)
            };
            [defaults registerDefaults:registered];

            NSInteger mode = [defaults integerForKey:kNLGDKeyDarkMode];
            if (mode < NLGDDarkModeOff || mode > NLGDDarkModeForce) {
                mode = NLGDDarkModeOff;
            }
            gNLGDDarkMode = (NLGDDarkMode)mode;
            gNLGDLightStartMinutes = NLGDClampMinutes([defaults integerForKey:kNLGDKeyLightStartMinutes]);
            gNLGDDarkStartMinutes = NLGDClampMinutes([defaults integerForKey:kNLGDKeyDarkStartMinutes]);
        } @catch (NSException *exception) {
            gNLGDDarkMode = NLGDDarkModeOff;
            gNLGDLightStartMinutes = kNLGDDefaultLightStartMinutes;
            gNLGDDarkStartMinutes = kNLGDDefaultDarkStartMinutes;
        }
    });
}

static NLGDDarkMode NLGDGetDarkMode(void) {
    NLGDEnsurePrefsLoaded();
    return gNLGDDarkMode;
}

static NSInteger NLGDGetLightStartMinutes(void) {
    NLGDEnsurePrefsLoaded();
    return gNLGDLightStartMinutes;
}

static NSInteger NLGDGetDarkStartMinutes(void) {
    NLGDEnsurePrefsLoaded();
    return gNLGDDarkStartMinutes;
}

static BOOL NLGDIsDarkModeFeatureEnabled(void) {
    return NLGDGetDarkMode() != NLGDDarkModeOff;
}

static BOOL NLGDIsScheduleDarkNow(void) {
    NLGDEnsurePrefsLoaded();
    NSDateComponents *comps = [[NSCalendar currentCalendar] components:(NSCalendarUnitHour | NSCalendarUnitMinute) fromDate:[NSDate date]];
    NSInteger nowMinutes = comps.hour * 60 + comps.minute;
    NSInteger lightStart = gNLGDLightStartMinutes;
    NSInteger darkStart = gNLGDDarkStartMinutes;

    if (lightStart == darkStart) {
        return NO;
    }
    if (darkStart > lightStart) {
        // Normal day-light / night-dark (e.g. 06:00 light, 17:30 dark)
        return (nowMinutes >= darkStart || nowMinutes < lightStart);
    }
    // Inverted window (e.g. 02:00 dark, 10:00 light)
    return (nowMinutes >= darkStart && nowMinutes < lightStart);
}

static BOOL NLGDShouldApplyDarkNow(void) {
    NLGDDarkMode mode = NLGDGetDarkMode();
    if (mode == NLGDDarkModeForce) {
        return YES;
    }
    if (mode == NLGDDarkModeSchedule) {
        return NLGDIsScheduleDarkNow();
    }
    return NO;
}

static void NLGDSetDarkMode(NLGDDarkMode mode) {
    NLGDEnsurePrefsLoaded();
    if (mode < NLGDDarkModeOff || mode > NLGDDarkModeForce) {
        mode = NLGDDarkModeOff;
    }
    gNLGDDarkMode = mode;

    @try {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setInteger:(NSInteger)mode forKey:kNLGDKeyDarkMode];
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
    NLGDUpdateScheduleTimer();
}

static void NLGDSetLightStartMinutes(NSInteger minutes) {
    NLGDEnsurePrefsLoaded();
    gNLGDLightStartMinutes = NLGDClampMinutes(minutes);
    @try {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setInteger:gNLGDLightStartMinutes forKey:kNLGDKeyLightStartMinutes];
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
    NLGDUpdateScheduleTimer();
}

static void NLGDSetDarkStartMinutes(NSInteger minutes) {
    NLGDEnsurePrefsLoaded();
    gNLGDDarkStartMinutes = NLGDClampMinutes(minutes);
    @try {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setInteger:gNLGDDarkStartMinutes forKey:kNLGDKeyDarkStartMinutes];
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
    NLGDUpdateScheduleTimer();
}

static void NLGDResetPreferences(void) {
    NLGDEnsurePrefsLoaded();
    gNLGDDarkMode = NLGDDarkModeOff;
    gNLGDLightStartMinutes = kNLGDDefaultLightStartMinutes;
    gNLGDDarkStartMinutes = kNLGDDefaultDarkStartMinutes;

    @try {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setInteger:(NSInteger)NLGDDarkModeOff forKey:kNLGDKeyDarkMode];
        [defaults setInteger:kNLGDDefaultLightStartMinutes forKey:kNLGDKeyLightStartMinutes];
        [defaults setInteger:kNLGDDefaultDarkStartMinutes forKey:kNLGDKeyDarkStartMinutes];
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
    NLGDUpdateScheduleTimer();
}

// MARK: - Single-Shot Schedule Timer

static NSDate *NLGDNextOccurrenceOfMinutes(NSInteger targetMinutes, NSDate *fromDate) {
    NSCalendar *calendar = [NSCalendar currentCalendar];
    NSDateComponents *target = [calendar components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay) fromDate:fromDate];
    target.hour = targetMinutes / 60;
    target.minute = targetMinutes % 60;
    target.second = 0;

    NSDate *candidate = [calendar dateFromComponents:target];
    if (!candidate || [candidate timeIntervalSinceDate:fromDate] <= 1.0) {
        NSDateComponents *oneDay = [[NSDateComponents alloc] init];
        oneDay.day = 1;
        candidate = [calendar dateByAddingComponents:oneDay toDate:(candidate ?: fromDate) options:0];
    }
    return candidate;
}

static void NLGDUpdateScheduleTimer(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NLGDUpdateScheduleTimer();
        });
        return;
    }

    if (gNLGDScheduleTimer) {
        [gNLGDScheduleTimer invalidate];
        gNLGDScheduleTimer = nil;
    }

    if (NLGDGetDarkMode() != NLGDDarkModeSchedule) {
        return;
    }

    NSDate *now = [NSDate date];
    NSDate *nextLight = NLGDNextOccurrenceOfMinutes(gNLGDLightStartMinutes, now);
    NSDate *nextDark = NLGDNextOccurrenceOfMinutes(gNLGDDarkStartMinutes, now);
    NSDate *nextFire = nextLight;
    if (nextDark && (!nextFire || [nextDark timeIntervalSinceDate:nextFire] < 0)) {
        nextFire = nextDark;
    }
    if (!nextFire) return;

    NSTimeInterval interval = MAX(1.0, [nextFire timeIntervalSinceDate:now] + 0.5);
    gNLGDScheduleTimer = [NSTimer scheduledTimerWithTimeInterval:interval
                                                         repeats:NO
                                                           block:^(NSTimer *timer) {
                                                               gNLGDScheduleTimer = nil;
                                                               NLGDScheduleRefreshAllWindows();
                                                               NLGDUpdateScheduleTimer();
                                                           }];
}

// MARK: - Utility Guards

static BOOL NLGDClassNameContains(id obj, NSArray<NSString *> *keywords) {
    if (!obj) return NO;
    NSString *clsName = NSStringFromClass([obj class]);
    if (!clsName) return NO;
    for (NSString *kw in keywords) {
        if ([clsName rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

static BOOL NLGDIsPrivateOrSystemWindow(UIWindow *window) {
    if (!window) return YES;
    NSString *clsName = NSStringFromClass([window class]);
    if (!clsName || clsName.length == 0) return YES;
    if ([clsName hasPrefix:@"_"]) return YES;

    static NSArray<NSString *> *skipKeywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        skipKeywords = @[
            @"UITextEffectsWindow",
            @"UIRemoteKeyboardWindow",
            @"UIStatusBarWindow",
            @"Keyboard",
            @"StatusBar",
            @"TextEffects",
            @"InputSet",
            @"Alert",
            @"Dimming"
        ];
    });
    return NLGDClassNameContains(window, skipKeywords);
}

static BOOL NLGDIsInsideSettingsView(UIView *view) {
    UIView *cur = view;
    NSInteger guard = 0;
    while (cur && guard < 40) {
        if ([objc_getAssociatedObject(cur, kNLGDInsideSettingsKey) boolValue]) {
            return YES;
        }
        cur = cur.superview;
        guard++;
    }
    return NO;
}

static BOOL NLGDIsBlurOrEffectView(UIView *view) {
    if (!view) return NO;
    if ([view isKindOfClass:[UIVisualEffectView class]]) return YES;
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[@"Backdrop", @"Blur", @"VisualEffect"];
    });
    return NLGDClassNameContains(view, keywords);
}

static BOOL NLGDIsMapView(UIView *view) {
    if (!view) return NO;
    static NSArray<NSString *> *mapKeywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mapKeywords = @[@"MKMapView", @"MAMapView", @"BMKMapView", @"GMSMapView", @"MapView", @"QMapView"];
    });
    return NLGDClassNameContains(view, mapKeywords);
}

static BOOL NLGDIsBadgeView(UIView *view) {
    if (!view) return NO;
    if (NLGDClassNameContains(view, @[@"Badge"])) return YES;
    CGRect bounds = view.bounds;
    if (bounds.size.width > 0 && bounds.size.height > 0 &&
        bounds.size.width <= 22.0 && bounds.size.height <= 22.0) {
        return YES;
    }
    return NO;
}

static BOOL NLGDIsApplyingDark(void) {
    return [[NSThread currentThread].threadDictionary[kNLGDApplyingDarkKey] boolValue];
}

static void NLGDSetApplyingDark(BOOL flag) {
    [NSThread currentThread].threadDictionary[kNLGDApplyingDarkKey] = @(flag);
}

// MARK: - Dark Mode Color Helpers & View Adaptation

static BOOL NLGDExtractRGBA(UIColor *color, CGFloat *r, CGFloat *g, CGFloat *b, CGFloat *a) {
    if (!color) return NO;
    if ([color getRed:r green:g blue:b alpha:a]) {
        return YES;
    }
    CGFloat w = 0.0;
    if ([color getWhite:&w alpha:a]) {
        if (r) *r = w;
        if (g) *g = w;
        if (b) *b = w;
        return YES;
    }
    return NO;
}

static CGFloat NLGDLuminance(CGFloat r, CGFloat g, CGFloat b) {
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

static CGFloat NLGDSaturation(CGFloat r, CGFloat g, CGFloat b) {
    CGFloat maxV = MAX(r, MAX(g, b));
    CGFloat minV = MIN(r, MIN(g, b));
    if (maxV <= 0.0001) return 0.0;
    return (maxV - minV) / maxV;
}

static BOOL NLGDIsNearWhiteOpaque(UIColor *color) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (!NLGDExtractRGBA(color, &r, &g, &b, &a)) return NO;
    if (a < 0.85) return NO;
    return (NLGDLuminance(r, g, b) >= 0.85 && NLGDSaturation(r, g, b) <= 0.14);
}

static BOOL NLGDIsNearBlackOpaque(UIColor *color) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (!NLGDExtractRGBA(color, &r, &g, &b, &a)) return NO;
    if (a < 0.85) return NO;
    return (NLGDLuminance(r, g, b) <= 0.22 && NLGDSaturation(r, g, b) <= 0.18);
}

static UIColor *NLGDDarkBackgroundForView(UIView *view) {
    if ([view isKindOfClass:[UITableView class]] ||
        [view isKindOfClass:[UICollectionView class]] ||
        [view isKindOfClass:[UIScrollView class]] ||
        [view isKindOfClass:[UIWindow class]]) {
        return [UIColor colorWithRed:0x12/255.0 green:0x12/255.0 blue:0x12/255.0 alpha:1.0];
    }
    return [UIColor colorWithRed:0x1C/255.0 green:0x1C/255.0 blue:0x1E/255.0 alpha:1.0];
}

static UIColor *NLGDDarkTextColor(void) {
    return [UIColor colorWithRed:0xF2/255.0 green:0xF2/255.0 blue:0xF7/255.0 alpha:1.0];
}

static BOOL NLGDShouldSkipDarkView(UIView *view) {
    if (!view) return YES;
    if (NLGDIsInsideSettingsView(view)) return YES;
    if (view.alpha < 0.8) return YES;
    if ([view isKindOfClass:[UIImageView class]]) return YES;
    if (NLGDIsBlurOrEffectView(view)) return YES;
    if (NLGDIsMapView(view)) return YES;
    if (NLGDIsBadgeView(view)) return YES;
    return NO;
}

static void NLGDRestoreDarkOnView(UIView *view) {
    if (!view || ![NSThread isMainThread] || NLGDIsInsideSettingsView(view)) return;

    UIColor *origBg = objc_getAssociatedObject(view, kNLGDOrigBgColorKey);
    UIColor *origText = objc_getAssociatedObject(view, kNLGDOrigTextColorKey);
    NSNumber *origStyle = [view isKindOfClass:[UIWindow class]] ? objc_getAssociatedObject(view, kNLGDOrigUserInterfaceStyleKey) : nil;

    if (!origBg && !origText && !origStyle) {
        return;
    }

    if (NLGDIsApplyingDark()) return;
    NLGDSetApplyingDark(YES);

    @try {
        if (origBg) {
            view.backgroundColor = origBg;
            objc_setAssociatedObject(view, kNLGDOrigBgColorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        if (origText) {
            if ([view isKindOfClass:[UILabel class]]) {
                ((UILabel *)view).textColor = origText;
            } else if ([view isKindOfClass:[UITextView class]]) {
                ((UITextView *)view).textColor = origText;
            } else if ([view isKindOfClass:[UITextField class]]) {
                ((UITextField *)view).textColor = origText;
            }
            objc_setAssociatedObject(view, kNLGDOrigTextColorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        if (origStyle) {
            if (@available(iOS 13.0, *)) {
                view.overrideUserInterfaceStyle = (UIUserInterfaceStyle)[origStyle integerValue];
                objc_setAssociatedObject(view, kNLGDOrigUserInterfaceStyleKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    } @catch (NSException *exception) {
    } @finally {
        NLGDSetApplyingDark(NO);
    }
}

static void NLGDApplyDarkToView(UIView *view) {
    if (!view || ![NSThread isMainThread]) return;
    if (!NLGDShouldApplyDarkNow()) {
        NLGDRestoreDarkOnView(view);
        return;
    }

    if (NLGDShouldSkipDarkView(view)) return;
    if (NLGDIsApplyingDark()) return;
    NLGDSetApplyingDark(YES);

    @try {
        if ([view isKindOfClass:[UIWindow class]]) {
            if (@available(iOS 13.0, *)) {
                if (view.overrideUserInterfaceStyle != UIUserInterfaceStyleDark) {
                    if (objc_getAssociatedObject(view, kNLGDOrigUserInterfaceStyleKey) == nil) {
                        objc_setAssociatedObject(view, kNLGDOrigUserInterfaceStyleKey, @(view.overrideUserInterfaceStyle), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    }
                    view.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
                }
            }
        }

        if (![view isKindOfClass:[UIButton class]]) {
            UIColor *bg = view.backgroundColor;
            if (bg && NLGDIsNearWhiteOpaque(bg)) {
                if (objc_getAssociatedObject(view, kNLGDOrigBgColorKey) == nil) {
                    objc_setAssociatedObject(view, kNLGDOrigBgColorKey, bg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                view.backgroundColor = NLGDDarkBackgroundForView(view);
            }
        }

        if ([view isKindOfClass:[UILabel class]]) {
            UILabel *label = (UILabel *)view;
            UIColor *tc = label.textColor;
            if (tc && NLGDIsNearBlackOpaque(tc)) {
                if (objc_getAssociatedObject(label, kNLGDOrigTextColorKey) == nil) {
                    objc_setAssociatedObject(label, kNLGDOrigTextColorKey, tc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                label.textColor = NLGDDarkTextColor();
            }
        } else if ([view isKindOfClass:[UITextView class]]) {
            UITextView *tv = (UITextView *)view;
            UIColor *tc = tv.textColor;
            if (tc && NLGDIsNearBlackOpaque(tc)) {
                if (objc_getAssociatedObject(tv, kNLGDOrigTextColorKey) == nil) {
                    objc_setAssociatedObject(tv, kNLGDOrigTextColorKey, tc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                tv.textColor = NLGDDarkTextColor();
            }
        } else if ([view isKindOfClass:[UITextField class]]) {
            UITextField *tf = (UITextField *)view;
            UIColor *tc = tf.textColor;
            if (tc && NLGDIsNearBlackOpaque(tc)) {
                if (objc_getAssociatedObject(tf, kNLGDOrigTextColorKey) == nil) {
                    objc_setAssociatedObject(tf, kNLGDOrigTextColorKey, tc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                tf.textColor = NLGDDarkTextColor();
            }
        }
    } @catch (NSException *exception) {
    } @finally {
        NLGDSetApplyingDark(NO);
    }
}

// MARK: - WKWebView Dark CSS Toggle

static NSString *NLGDDarkWebViewJS(BOOL enable) {
    if (enable) {
        return @"(function(){"
               "var id='__nlgd_dark_style__';"
               "var el=document.getElementById(id);"
               "if(!el){"
               "  el=document.createElement('style');"
               "  el.id=id;"
               "  el.type='text/css';"
               "  el.textContent='html,body{background-color:#121212 !important;color:#F2F2F7 !important;} "
               "  div,section,article,main,header,footer,nav,ul,li,table,tr,td,th,p,span,h1,h2,h3,h4,h5,h6{"
               "    border-color:#2C2C2E !important;} "
               "  body{filter:invert(0.92) hue-rotate(180deg);} "
               "  img,video,picture,canvas,svg{filter:invert(1) hue-rotate(180deg) !important;}';"
               "  (document.head||document.documentElement).appendChild(el);"
               "}"
               "})();";
    } else {
        return @"(function(){"
               "var el=document.getElementById('__nlgd_dark_style__');"
               "if(el&&el.parentNode){el.parentNode.removeChild(el);}"
               "})();";
    }
}

static void NLGDApplyDarkCSSToWebView(WKWebView *webView, BOOL allowRemoveWhenOff) {
    if (!webView || ![NSThread isMainThread]) return;
    BOOL enabled = NLGDIsDarkModeFeatureEnabled();
    if (!enabled && !allowRemoveWhenOff) return;
    BOOL shouldDark = NLGDShouldApplyDarkNow();
    NSString *js = NLGDDarkWebViewJS(shouldDark);
    @try {
        [webView evaluateJavaScript:js completionHandler:nil];
    } @catch (NSException *exception) {
    }
}

// MARK: - Throttled Window Tree Refresh

static void NLGDRefreshViewTree(UIView *view, NSInteger depth) {
    if (!view || depth > 28) return;
    if (NLGDIsInsideSettingsView(view)) return;

    if ([view isKindOfClass:[WKWebView class]]) {
        NLGDApplyDarkCSSToWebView((WKWebView *)view, YES);
    }
    NLGDApplyDarkToView(view);

    for (UIView *sub in [view.subviews copy]) {
        NLGDRefreshViewTree(sub, depth + 1);
    }
}

static void NLGDScheduleRefreshAllWindows(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NLGDScheduleRefreshAllWindows();
        });
        return;
    }
    if (gNLGDRefreshScheduled) return;
    gNLGDRefreshScheduled = YES;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        gNLGDRefreshScheduled = NO;

        NSArray<UIWindow *> *windows = nil;
        if (@available(iOS 13.0, *)) {
            NSMutableArray<UIWindow *> *collected = [NSMutableArray array];
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    UIWindowScene *ws = (UIWindowScene *)scene;
                    [collected addObjectsFromArray:ws.windows];
                }
            }
            windows = collected;
        } else {
            windows = [UIApplication sharedApplication].windows;
        }

        BOOL darkActive = NLGDShouldApplyDarkNow();

        for (UIWindow *win in windows) {
            if (NLGDIsPrivateOrSystemWindow(win)) continue;
            if (win.rootViewController) {
                if (@available(iOS 13.0, *)) {
                    @try {
                        if (darkActive) {
                            if (objc_getAssociatedObject(win.rootViewController, kNLGDOrigUserInterfaceStyleKey) == nil) {
                                objc_setAssociatedObject(win.rootViewController, kNLGDOrigUserInterfaceStyleKey, @(win.rootViewController.overrideUserInterfaceStyle), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                            }
                            if (win.rootViewController.overrideUserInterfaceStyle != UIUserInterfaceStyleDark) {
                                win.rootViewController.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
                            }
                        } else {
                            NSNumber *origVCStyle = objc_getAssociatedObject(win.rootViewController, kNLGDOrigUserInterfaceStyleKey);
                            if (origVCStyle) {
                                win.rootViewController.overrideUserInterfaceStyle = (UIUserInterfaceStyle)[origVCStyle integerValue];
                                objc_setAssociatedObject(win.rootViewController, kNLGDOrigUserInterfaceStyleKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                            }
                        }
                    } @catch (NSException *e) {
                    }
                }
                [win.rootViewController setNeedsStatusBarAppearanceUpdate];
            }
            NLGDRefreshViewTree(win, 0);
        }
    });
}

// MARK: - In-App Settings Panel (3-Finger Long Press)

@interface NLGDLongPressGestureRecognizer : UILongPressGestureRecognizer
@end

@implementation NLGDLongPressGestureRecognizer
@end

@interface NLGDSettingsViewController : UITableViewController
@end

@implementation NLGDSettingsViewController

- (instancetype)init {
    if (@available(iOS 13.0, *)) {
        self = [super initWithStyle:UITableViewStyleInsetGrouped];
    } else {
        self = [super initWithStyle:UITableViewStyleGrouped];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"NoLiquidGlassDark";
    objc_setAssociatedObject(self.view, kNLGDInsideSettingsKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (self.navigationController) {
        objc_setAssociatedObject(self.navigationController.view, kNLGDInsideSettingsKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self
                             action:@selector(nlgd_dismiss)];
}

- (void)nlgd_dismiss {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) {
        return (NLGDGetDarkMode() == NLGDDarkModeSchedule) ? 3 : 1;
    }
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return (section == 0) ? @"外观设置" : nil;
}

- (NSString *)nlgd_formatMinutes:(NSInteger)minutes {
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)(minutes / 60), (long)(minutes % 60)];
}

- (NSDate *)nlgd_dateForMinutes:(NSInteger)minutes {
    NSCalendar *calendar = [NSCalendar currentCalendar];
    NSDateComponents *comps = [calendar components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay) fromDate:[NSDate date]];
    comps.hour = minutes / 60;
    comps.minute = minutes % 60;
    comps.second = 0;
    return [calendar dateFromComponents:comps] ?: [NSDate date];
}

- (NSString *)nlgd_darkModeSubtitleForMode:(NLGDDarkMode)mode {
    switch (mode) {
        case NLGDDarkModeSchedule:
            return [NSString stringWithFormat:@"按本地时间自动切换：%@ 浅色，%@ 深色",
                    [self nlgd_formatMinutes:NLGDGetLightStartMinutes()],
                    [self nlgd_formatMinutes:NLGDGetDarkStartMinutes()]];
        case NLGDDarkModeForce:
            return @"忽略时间与 App 浅色锁，始终强制启用深色适配";
        case NLGDDarkModeOff:
        default:
            return @"已关闭，对视图与 WebView 零深色 Hook";
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"「去除强制液态玻璃」黑名单始终常开，防止强开液态玻璃时闪退。切换「深色模式」后重开 App 效果最完整。三指长按屏幕 0.7 秒可随时呼出此面板。";
    }
    return @"偏好设置按 App 独立保存（NoLiquidGlassDark v2.0.0）";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0 && indexPath.row == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        UILabel *titleLabel = [[UILabel alloc] init];
        titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        titleLabel.text = @"深色模式（实验性）";
        titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];

        UILabel *subtitleLabel = [[UILabel alloc] init];
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        subtitleLabel.tag = 9001;
        NLGDDarkMode currentMode = NLGDGetDarkMode();
        subtitleLabel.text = [self nlgd_darkModeSubtitleForMode:currentMode];
        subtitleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        subtitleLabel.numberOfLines = 0;
        if (@available(iOS 13.0, *)) {
            subtitleLabel.textColor = [UIColor secondaryLabelColor];
        } else {
            subtitleLabel.textColor = [UIColor grayColor];
        }

        UISegmentedControl *segmented = [[UISegmentedControl alloc] initWithItems:@[@"关闭", @"按时间", @"强制深色"]];
        segmented.translatesAutoresizingMaskIntoConstraints = NO;
        segmented.selectedSegmentIndex = (NSInteger)currentMode;
        [segmented addTarget:self action:@selector(nlgd_darkModeChanged:) forControlEvents:UIControlEventValueChanged];

        [cell.contentView addSubview:titleLabel];
        [cell.contentView addSubview:subtitleLabel];
        [cell.contentView addSubview:segmented];

        [NSLayoutConstraint activateConstraints:@[
            [titleLabel.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:12.0],
            [titleLabel.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
            [titleLabel.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16.0],

            [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:4.0],
            [subtitleLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
            [subtitleLabel.trailingAnchor constraintEqualToAnchor:titleLabel.trailingAnchor],

            [segmented.topAnchor constraintEqualToAnchor:subtitleLabel.bottomAnchor constant:10.0],
            [segmented.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
            [segmented.trailingAnchor constraintEqualToAnchor:titleLabel.trailingAnchor],
            [segmented.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-12.0]
        ]];
        return cell;
    }

    if (indexPath.section == 0 && (indexPath.row == 1 || indexPath.row == 2)) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        BOOL isLightRow = (indexPath.row == 1);
        cell.textLabel.text = isLightRow ? @"浅色开始时间" : @"深色开始时间";

        UIDatePicker *picker = [[UIDatePicker alloc] init];
        picker.datePickerMode = UIDatePickerModeTime;
        if (@available(iOS 14.0, *)) {
            picker.preferredDatePickerStyle = UIDatePickerStyleCompact;
        }
        picker.locale = [NSLocale localeWithLocaleIdentifier:@"en_GB"]; // 24-hour HH:mm
        picker.date = [self nlgd_dateForMinutes:(isLightRow ? NLGDGetLightStartMinutes() : NLGDGetDarkStartMinutes())];
        picker.tag = isLightRow ? 9101 : 9102;
        [picker addTarget:self action:@selector(nlgd_timePickerChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = picker;
        return cell;
    }

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.text = @"恢复默认设置";
    cell.textLabel.textAlignment = NSTextAlignmentCenter;
    if (@available(iOS 13.0, *)) {
        cell.textLabel.textColor = [UIColor systemRedColor];
    } else {
        cell.textLabel.textColor = [UIColor redColor];
    }
    return cell;
}

- (void)nlgd_darkModeChanged:(UISegmentedControl *)sender {
    NLGDDarkMode mode = (NLGDDarkMode)sender.selectedSegmentIndex;
    NLGDSetDarkMode(mode);
    if (mode != NLGDDarkModeOff) {
        NLGDInitDarkGroupIfNeeded();
    }

    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationAutomatic];
    [[NSNotificationCenter defaultCenter] postNotificationName:kNLGDPreferencesChangedNotification object:nil];
    NLGDScheduleRefreshAllWindows();
}

- (void)nlgd_timePickerChanged:(UIDatePicker *)sender {
    NSDateComponents *comps = [[NSCalendar currentCalendar] components:(NSCalendarUnitHour | NSCalendarUnitMinute) fromDate:sender.date];
    NSInteger minutes = comps.hour * 60 + comps.minute;
    if (sender.tag == 9101) {
        NLGDSetLightStartMinutes(minutes);
    } else if (sender.tag == 9102) {
        NLGDSetDarkStartMinutes(minutes);
    }

    NSIndexPath *darkIndexPath = [NSIndexPath indexPathForRow:0 inSection:0];
    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:darkIndexPath];
    UILabel *subtitleLabel = (UILabel *)[cell.contentView viewWithTag:9001];
    if ([subtitleLabel isKindOfClass:[UILabel class]]) {
        subtitleLabel.text = [self nlgd_darkModeSubtitleForMode:NLGDGetDarkMode()];
    }

    [[NSNotificationCenter defaultCenter] postNotificationName:kNLGDPreferencesChangedNotification object:nil];
    NLGDScheduleRefreshAllWindows();
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1 && indexPath.row == 0) {
        NLGDResetPreferences();
        [tableView reloadData];
        [[NSNotificationCenter defaultCenter] postNotificationName:kNLGDPreferencesChangedNotification object:nil];
        NLGDScheduleRefreshAllWindows();
    }
}

@end

static UIViewController *NLGDTopMostViewController(UIWindow *window) {
    UIViewController *top = window.rootViewController;
    while (top) {
        if (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
            top = top.presentedViewController;
        } else if ([top isKindOfClass:[UINavigationController class]]) {
            UIViewController *visible = ((UINavigationController *)top).visibleViewController;
            if (visible && visible != top) {
                top = visible;
            } else {
                break;
            }
        } else if ([top isKindOfClass:[UITabBarController class]]) {
            UIViewController *selected = ((UITabBarController *)top).selectedViewController;
            if (selected && selected != top) {
                top = selected;
            } else {
                break;
            }
        } else {
            break;
        }
    }
    return top;
}

@interface NLGDGestureTarget : NSObject
+ (instancetype)shared;
- (void)handleThreeFingerLongPress:(UILongPressGestureRecognizer *)gesture;
@end

@implementation NLGDGestureTarget

+ (instancetype)shared {
    static NLGDGestureTarget *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[NLGDGestureTarget alloc] init];
    });
    return instance;
}

- (void)handleThreeFingerLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    if (![NSThread isMainThread]) return;

    UIWindow *window = [gesture.view isKindOfClass:[UIWindow class]] ? (UIWindow *)gesture.view : gesture.view.window;
    if (!window || NLGDIsPrivateOrSystemWindow(window)) return;

    UIViewController *top = NLGDTopMostViewController(window);
    if (!top) return;

    if ([top isKindOfClass:[NLGDSettingsViewController class]] ||
        ([top isKindOfClass:[UINavigationController class]] &&
         [((UINavigationController *)top).viewControllers.firstObject isKindOfClass:[NLGDSettingsViewController class]])) {
        return;
    }

    @try {
        NLGDSettingsViewController *settingsVC = [[NLGDSettingsViewController alloc] init];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:settingsVC];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        [top presentViewController:nav animated:YES completion:nil];
    } @catch (NSException *exception) {
    }
}

@end

static void NLGDInstallGestureOnWindow(UIWindow *window) {
    if (!window || ![NSThread isMainThread]) return;
    if (NLGDIsPrivateOrSystemWindow(window)) return;
    if ([objc_getAssociatedObject(window, kNLGDGestureInstalledKey) boolValue]) {
        return;
    }

    @try {
        NSArray<UIGestureRecognizer *> *existing = window.gestureRecognizers;
        if (existing) {
            for (UIGestureRecognizer *gr in existing) {
                if ([gr isKindOfClass:[NLGDLongPressGestureRecognizer class]]) {
                    objc_setAssociatedObject(window, kNLGDGestureInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    return;
                }
            }
        }

        NLGDLongPressGestureRecognizer *longPress = [[NLGDLongPressGestureRecognizer alloc]
            initWithTarget:[NLGDGestureTarget shared]
                    action:@selector(handleThreeFingerLongPress:)];
        longPress.numberOfTouchesRequired = 3;
        longPress.minimumPressDuration = 0.7;
        longPress.cancelsTouchesInView = NO;
        longPress.delaysTouchesBegan = NO;
        longPress.delaysTouchesEnded = NO;

        [window addGestureRecognizer:longPress];
        objc_setAssociatedObject(window, kNLGDGestureInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (NSException *exception) {
    }
}

// MARK: - GestureGroup (Always Active, Installs 3-Finger Long Press Only)

%group GestureGroup

%hook UIWindow

- (void)makeKeyAndVisible {
    %orig;
    NLGDInstallGestureOnWindow(self);
    if (NLGDIsDarkModeFeatureEnabled() && !NLGDIsPrivateOrSystemWindow(self)) {
        NLGDApplyDarkToView(self);
    }
}

%end

%hook UIViewController

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if (![NSThread isMainThread]) return;
    if (NLGDShouldApplyDarkNow()) {
        @try {
            if (@available(iOS 13.0, *)) {
                if (!NLGDIsInsideSettingsView(self.viewIfLoaded)) {
                    if (objc_getAssociatedObject(self, kNLGDOrigUserInterfaceStyleKey) == nil) {
                        objc_setAssociatedObject(self, kNLGDOrigUserInterfaceStyleKey, @(self.overrideUserInterfaceStyle), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    }
                    if (self.overrideUserInterfaceStyle != UIUserInterfaceStyleDark) {
                        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
                    }
                }
            }
            if (self.viewIfLoaded) {
                NLGDApplyDarkToView(self.viewIfLoaded);
            }
        } @catch (NSException *exception) {
        }
    }
}

%end

%end

// MARK: - DarkModeGroup (Only Initialized When Dark Mode != Off)

%group DarkModeGroup

%hook UIWindow

- (void)setOverrideUserInterfaceStyle:(UIUserInterfaceStyle)style {
    if (NLGDShouldApplyDarkNow() &&
        !NLGDIsApplyingDark() &&
        !NLGDIsPrivateOrSystemWindow(self) &&
        style != UIUserInterfaceStyleDark) {
        if (objc_getAssociatedObject(self, kNLGDOrigUserInterfaceStyleKey) == nil) {
            objc_setAssociatedObject(self, kNLGDOrigUserInterfaceStyleKey, @(style), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        %orig(UIUserInterfaceStyleDark);
        return;
    }
    %orig;
}

%end

%hook UIViewController

- (void)setOverrideUserInterfaceStyle:(UIUserInterfaceStyle)style {
    if (NLGDShouldApplyDarkNow() &&
        !NLGDIsInsideSettingsView(self.viewIfLoaded) &&
        style != UIUserInterfaceStyleDark) {
        %orig(UIUserInterfaceStyleDark);
        return;
    }
    %orig;
}

%end

%hook UIView

- (void)didMoveToWindow {
    %orig;
    if (!NLGDIsDarkModeFeatureEnabled()) return;
    NLGDApplyDarkToView(self);
}

- (void)setBackgroundColor:(UIColor *)backgroundColor {
    if (!NLGDIsDarkModeFeatureEnabled()) {
        %orig;
        return;
    }
    if ([NSThread isMainThread] &&
        !NLGDIsApplyingDark() &&
        ![self isKindOfClass:[UIButton class]] &&
        !NLGDShouldSkipDarkView(self) &&
        NLGDShouldApplyDarkNow() &&
        NLGDIsNearWhiteOpaque(backgroundColor)) {
        objc_setAssociatedObject(self, kNLGDOrigBgColorKey, backgroundColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        %orig(NLGDDarkBackgroundForView(self));
        return;
    }
    %orig;
}

%end

%hook UILabel

- (void)setTextColor:(UIColor *)textColor {
    if (!NLGDIsDarkModeFeatureEnabled()) {
        %orig;
        return;
    }
    if ([NSThread isMainThread] &&
        !NLGDIsApplyingDark() &&
        !NLGDShouldSkipDarkView(self) &&
        NLGDShouldApplyDarkNow() &&
        NLGDIsNearBlackOpaque(textColor)) {
        objc_setAssociatedObject(self, kNLGDOrigTextColorKey, textColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        %orig(NLGDDarkTextColor());
        return;
    }
    %orig;
}

%end

%hook UITextView

- (void)setTextColor:(UIColor *)textColor {
    if (!NLGDIsDarkModeFeatureEnabled()) {
        %orig;
        return;
    }
    if ([NSThread isMainThread] &&
        !NLGDIsApplyingDark() &&
        !NLGDShouldSkipDarkView(self) &&
        NLGDShouldApplyDarkNow() &&
        NLGDIsNearBlackOpaque(textColor)) {
        objc_setAssociatedObject(self, kNLGDOrigTextColorKey, textColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        %orig(NLGDDarkTextColor());
        return;
    }
    %orig;
}

%end

%hook UITextField

- (void)setTextColor:(UIColor *)textColor {
    if (!NLGDIsDarkModeFeatureEnabled()) {
        %orig;
        return;
    }
    if ([NSThread isMainThread] &&
        !NLGDIsApplyingDark() &&
        !NLGDShouldSkipDarkView(self) &&
        NLGDShouldApplyDarkNow() &&
        NLGDIsNearBlackOpaque(textColor)) {
        objc_setAssociatedObject(self, kNLGDOrigTextColorKey, textColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        %orig(NLGDDarkTextColor());
        return;
    }
    %orig;
}

%end

%hook WKWebView

- (instancetype)initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)configuration {
    WKWebView *wv = %orig;
    if (!NLGDIsDarkModeFeatureEnabled()) {
        return wv;
    }
    @try {
        if (wv && configuration.userContentController &&
            ![objc_getAssociatedObject(wv, kNLGDWebScriptInstalledKey) boolValue]) {
            NSString *scriptSource = NLGDDarkWebViewJS(NLGDShouldApplyDarkNow());
            WKUserScript *script = [[WKUserScript alloc] initWithSource:scriptSource
                                                          injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                       forMainFrameOnly:YES];
            [configuration.userContentController addUserScript:script];
            objc_setAssociatedObject(wv, kNLGDWebScriptInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    } @catch (NSException *exception) {
    }
    return wv;
}

- (void)didMoveToWindow {
    %orig;
    if (!NLGDIsDarkModeFeatureEnabled()) return;
    NLGDApplyDarkCSSToWebView(self, NO);
}

- (WKNavigation *)loadRequest:(NSURLRequest *)request {
    WKNavigation *nav = %orig;
    if (!NLGDIsDarkModeFeatureEnabled()) {
        return nav;
    }
    __weak WKWebView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (weakSelf) {
            NLGDApplyDarkCSSToWebView(weakSelf, NO);
        }
    });
    return nav;
}

- (WKNavigation *)loadHTMLString:(NSString *)string baseURL:(NSURL *)baseURL {
    WKNavigation *nav = %orig;
    if (!NLGDIsDarkModeFeatureEnabled()) {
        return nav;
    }
    __weak WKWebView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (weakSelf) {
            NLGDApplyDarkCSSToWebView(weakSelf, NO);
        }
    });
    return nav;
}

%end

%end

// MARK: - Initialization

static void NLGDInitDarkGroupIfNeeded(void) {
    if (gNLGDDarkGroupInited) return;
    gNLGDDarkGroupInited = YES;
    %init(DarkModeGroup);
}

%ctor {
    // Always block force-Liquid-Glass keys immediately
    %init(BlockGlassGroup);
    // Always install 3-finger long-press settings gesture
    %init(GestureGroup);

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
                    if (NLGDIsDarkModeFeatureEnabled()) {
                        NLGDInitDarkGroupIfNeeded();
                        NLGDScheduleRefreshAllWindows();
                        NLGDUpdateScheduleTimer();
                    }
                }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
                    if (NLGDGetDarkMode() == NLGDDarkModeSchedule) {
                        NLGDInitDarkGroupIfNeeded();
                        NLGDScheduleRefreshAllWindows();
                        NLGDUpdateScheduleTimer();
                    }
                }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
                    if (NLGDGetDarkMode() == NLGDDarkModeSchedule) {
                        NLGDScheduleRefreshAllWindows();
                        NLGDUpdateScheduleTimer();
                    }
                }];
}
