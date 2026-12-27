// NoLiquidGlass - generic blacklist tweak.
// Inject into an app that crashes when Facet force-enables Liquid Glass
// globally. Inside that process, reads of the two force-enable keys
// return false, so the app behaves as if the global switches were off.
// Other apps are unaffected. No bundle ID is hardcoded.

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>

static BOOL NLGIsBlockedKey(NSString *key) {
    return [key isEqualToString:@"com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck"]
        || [key isEqualToString:@"com.apple.SwiftUI.IgnoreSolariumOptOut"];
}

static BOOL NLGIsBlockedCFKey(CFStringRef key) {
    if (!key) return NO;
    return CFStringCompare(key, CFSTR("com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck"), 0) == kCFCompareEqualTo
        || CFStringCompare(key, CFSTR("com.apple.SwiftUI.IgnoreSolariumOptOut"), 0) == kCFCompareEqualTo;
}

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

%ctor {
    %init;
}
