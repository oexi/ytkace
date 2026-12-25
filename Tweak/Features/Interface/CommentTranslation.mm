// Comment Translation Language: the Translate button on a comment uses the
// language picked in settings instead of the one YouTube chose.
//
// The server decides the language and sends it inside the button's command, as
// a base64 protobuf ("action"). The translate request returns whatever language
// that protobuf names, so it's swapped just before YouTube sends the request.
// The button's text ("Translate to English") is changed to match.
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <string>

NSString * const YTKACECommentTranslateLanguageKey = @"YTKACE.Preference.Comments.TranslateLanguage";

NSArray<NSString *> *YTKACECommentTranslateNames(void) {
    return @[@"Default", @"English", @"Chinese (Simplified)", @"Chinese (Traditional)",
             @"Japanese", @"Korean", @"Spanish", @"Portuguese", @"French", @"German",
             @"Italian", @"Dutch", @"Polish", @"Turkish", @"Russian", @"Arabic",
             @"Hindi", @"Indonesian", @"Vietnamese", @"Thai"];
}

NSArray<NSString *> *YTKACECommentTranslateCodes(void) {
    return @[@"", @"en", @"zh-Hans", @"zh-Hant", @"ja", @"ko", @"es", @"pt", @"fr", @"de",
             @"it", @"nl", @"pl", @"tr", @"ru", @"ar", @"hi", @"id", @"vi", @"th"];
}

#pragma mark - Setting

static os_unfair_lock YTKACETranslateLock = OS_UNFAIR_LOCK_INIT;
static BOOL YTKACETranslateLoaded;
static BOOL YTKACETranslateUnavailable;
static NSString *YTKACETranslateCode;

// The picked language code, nil on Default. Every text node asks for this, also
// off the main thread, hence the cache and the lock.
static NSString *YTKACETranslateLanguage(void) {
    os_unfair_lock_lock(&YTKACETranslateLock);
    if (!YTKACETranslateLoaded) {
        YTKACETranslateLoaded = YES;
        id stored = YTKACEPreferenceObject(YTKACECommentTranslateLanguageKey);
        const BOOL picked = !YTKACETranslateUnavailable && [stored isKindOfClass:NSString.class] &&
            [stored length] != 0 && [YTKACECommentTranslateCodes() containsObject:stored];
        YTKACETranslateCode = picked ? [stored copy] : nil;
    }
    NSString *language = YTKACETranslateCode;
    os_unfair_lock_unlock(&YTKACETranslateLock);
    return language;
}

static id YTKACETranslateGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

#pragma mark - Request

static bool YTKACETranslateVarint(const std::string &data, size_t &offset, uint64_t &value) {
    value = 0;
    for (unsigned shift = 0; shift < 64 && offset < data.size(); shift += 7) {
        const uint8_t byte = (uint8_t)data[offset++];
        value |= (uint64_t)(byte & 0x7f) << shift;
        if (byte < 0x80) return true;
    }
    return false;
}

// Passes the contents of the first text or message field with this number to
// edit and puts the result back. False, with the message unchanged, if the
// field isn't there, edit declines, or the bytes aren't a valid message.
template <typename Edit>
static bool YTKACETranslateEditField(std::string &message, uint64_t number, Edit edit) {
    size_t offset = 0;
    while (offset < message.size()) {
        uint64_t key = 0, value = 0;
        if (!YTKACETranslateVarint(message, offset, key)) return false;
        const size_t start = offset;
        switch (key & 7) {
            case 0: if (!YTKACETranslateVarint(message, offset, value)) return false; continue;
            case 1: offset += 8; continue;
            case 5: offset += 4; continue;
            case 2: break;
            default: return false;
        }
        if (!YTKACETranslateVarint(message, offset, value) || value > message.size() - offset) return false;
        const size_t length = (size_t)value;
        if (key >> 3 != number) {
            offset += length;
            continue;
        }
        std::string payload = message.substr(offset, length);
        if (!edit(payload)) return false;
        std::string field;
        for (value = payload.size(); value > 0x7f; value >>= 7) field.push_back((char)(value | 0x80));
        field.push_back((char)value);
        message.replace(start, offset + length - start, field + payload);
        return true;
    }
    return false;
}

// Field 31 holds the translate parameters, and its field 4 the language. Other
// comment actions (like, report, …) don't have it and are left alone.
static bool YTKACETranslateSetLanguage(std::string &action, const std::string &language) {
    return YTKACETranslateEditField(action, 31, [&](std::string &parameters) {
        return YTKACETranslateEditField(parameters, 4, [&](std::string &target) {
            if (target.empty() || target.size() > 20) return false;
            for (const char character : target) {
                if (!isalnum((unsigned char)character) && character != '-' && character != '_') return false;
            }
            target = language;
            return true;
        });
    });
}

// The action with the picked language in it, or nil if it isn't a translation.
static NSString *YTKACETranslateAction(NSString *action, NSString *language) {
    if (![action isKindOfClass:NSString.class] || action.length == 0) return nil;
    NSString *base64 = [[action.stringByRemovingPercentEncoding ?: action
        stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
        stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (base64.length % 4 != 0) base64 = [base64 stringByAppendingString:@"="];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    if (data.length == 0) return nil;
    std::string bytes((const char *)data.bytes, data.length);
    if (!YTKACETranslateSetLanguage(bytes, language.UTF8String)) return nil;
    NSString *encoded = [[NSData dataWithBytes:bytes.data() length:bytes.size()] base64EncodedStringWithOptions:0];
    return [[[encoded stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
        stringByReplacingOccurrencesOfString:@"/" withString:@"_"]
        stringByReplacingOccurrencesOfString:@"=" withString:@"%3D"];
}

// YouTube keeps the endpoint for the button's next tap, so a copy is changed.
static id YTKACETranslateEndpoint(id endpoint) {
    NSString *language = YTKACETranslateLanguage();
    if (language == nil) return endpoint;
    // YouTube sends actionsArray when it has entries and action otherwise.
    NSArray *actions = YTKACETranslateGet(endpoint, @"actionsArray");
    const BOOL list = [actions isKindOfClass:NSArray.class] && actions.count != 0;
    if (!list) {
        id action = YTKACETranslateGet(endpoint, @"action");
        actions = action != nil ? @[action] : @[];
    }
    NSMutableArray *updated = [NSMutableArray arrayWithCapacity:actions.count];
    BOOL changed = NO;
    for (id action in actions) {
        NSString *replacement = YTKACETranslateAction(action, language);
        if (replacement != nil) changed = YES;
        [updated addObject:replacement ?: action];
    }
    if (!changed) return endpoint;
    id copy = [endpoint copy];
    SEL setter = NSSelectorFromString(list ? @"setActionsArray:" : @"setAction:");
    if (![copy respondsToSelector:setter]) return endpoint;
    ((void (*)(id, SEL, id))objc_msgSend)(copy, setter, list ? updated : updated.firstObject);
    YTKACEDebugLog(@"comments", @"translating to %@", language);
    return copy;
}

static IMP OriginalPerformCommentAction;

static void YTKACEPerformCommentAction(id receiver, SEL selector, id endpoint, id nonce, id tracking,
                                       id response, id error) {
    ((void (*)(id, SEL, id, id, id, id, id))OriginalPerformCommentAction)(
        receiver, selector, YTKACETranslateEndpoint(endpoint), nonce, tracking, response, error);
}

#pragma mark - Button text

// The part of the button's text to replace. The same button goes on to show
// "Translating…" and "See original (Translated by Google)", which stay: in
// every YouTube language the first ends in an ellipsis and the second names Google.
static NSRange YTKACETranslatePromptRange(NSString *text) {
    static NSCharacterSet *kept;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *skipped = [NSMutableCharacterSet characterSetWithCharactersInString:
            @"\uFFFC\u200E\u200F\u202A\u202B\u202C\u202D\u202E\u2066\u2067\u2068\u2069\u061C"];
        [skipped formUnionWithCharacterSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        kept = skipped.invertedSet;
    });
    const NSRange none = NSMakeRange(NSNotFound, 0);
    if (text.length == 0 || text.length > 120) return none;
    const NSRange first = [text rangeOfCharacterFromSet:kept];
    if (first.location == NSNotFound) return none;
    const NSRange last = [text rangeOfCharacterFromSet:kept options:NSBackwardsSearch];
    const NSRange range = NSMakeRange(first.location, NSMaxRange(last) - first.location);
    NSString *prompt = [text substringWithRange:range];
    if ([prompt hasSuffix:@"…"] || [prompt hasSuffix:@"..."] || [prompt containsString:@"Google"]) return none;
    return range;
}

// The identifier is on the text itself or on the button right around it.
static BOOL YTKACEInTranslateButton(id node) {
    for (NSUInteger depth = 0; node != nil && depth < 4; depth++) {
        id identifier = YTKACETranslateGet(node, @"accessibilityIdentifier");
        if ([identifier isKindOfClass:NSString.class] &&
            [identifier isEqualToString:@"id.ui.comments.translate.button"]) return YES;
        node = YTKACETranslateGet(node, @"supernode");
    }
    return NO;
}

// Called from the ELMTextNode setAttributedText: hook for every text node.
NSAttributedString *YTKACECommentTranslateText(id node, NSAttributedString *value) {
    NSString *language = YTKACETranslateLanguage();
    if (language == nil || ![value isKindOfClass:NSAttributedString.class]) return value;
    const NSRange range = YTKACETranslatePromptRange(value.string);
    if (range.location == NSNotFound || !YTKACEInTranslateButton(node)) return value;
    NSString *name = YTKACECommentTranslateNames()[[YTKACECommentTranslateCodes() indexOfObject:language]];
    NSString *label = [NSString stringWithFormat:YTKACELocalized(@"Translate to %@"), YTKACELocalized(name)];
    if ([[value.string substringWithRange:range] isEqualToString:label]) return value;
    NSMutableAttributedString *text = [value mutableCopy];
    [text replaceCharactersInRange:range withString:label];
    return text;
}

// A new node gets its text before its identifier and its place in the button,
// so the text is checked again once each of those is known.
static void YTKACETranslateRefresh(id node) {
    if (YTKACETranslateLanguage() == nil) return;
    NSAttributedString *current = YTKACETranslateGet(node, @"attributedText");
    NSAttributedString *text = YTKACECommentTranslateText(node, current);
    if (text == current) return;
    ((void (*)(id, SEL, id))objc_msgSend)(node, @selector(setAttributedText:), text);
}

static IMP OriginalTranslateSetElement;
static IMP OriginalTranslateDidLoad;

static void YTKACETranslateSetElement(id receiver, SEL selector, id element) {
    ((void (*)(id, SEL, id))OriginalTranslateSetElement)(receiver, selector, element);
    YTKACETranslateRefresh(receiver);
}

static void YTKACETranslateDidLoad(id receiver, SEL selector) {
    ((void (*)(id, SEL))OriginalTranslateDidLoad)(receiver, selector);
    YTKACETranslateRefresh(receiver);
}

#pragma mark - Install

static BOOL YTKACETranslateHook(NSString *className, NSString *selectorName, const char *types,
                                IMP replacement, IMP *original) {
    Method method = class_getInstanceMethod(NSClassFromString(className), NSSelectorFromString(selectorName));
    // Only the shapes this was written for.
    if (method == NULL || strcmp(method_getTypeEncoding(method), types) != 0) return NO;
    return YTKACEInstallInstanceHook(className, selectorName, replacement, original);
}

void YTKACEInstallCommentTranslationHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Without the request hook the button text would promise the wrong language.
        if (!YTKACETranslateHook(@"YTCommentServiceImpl",
                @"performCommentActionWithEndpoint:csn:clickTrackingParams:innerTubeResponseBlock:errorBlock:",
                "v56@0:8@16@24@32@?40@?48", (IMP)YTKACEPerformCommentAction, &OriginalPerformCommentAction)) {
            os_unfair_lock_lock(&YTKACETranslateLock);
            YTKACETranslateUnavailable = YES;
            YTKACETranslateLoaded = NO;
            os_unfair_lock_unlock(&YTKACETranslateLock);
            return;
        }
        YTKACETranslateHook(@"ELMTextNode", @"setElement:", "v24@0:8@16",
                            (IMP)YTKACETranslateSetElement, &OriginalTranslateSetElement);
        YTKACETranslateHook(@"ELMTextNode", @"didLoad", "v16@0:8",
                            (IMP)YTKACETranslateDidLoad, &OriginalTranslateDidLoad);
        [NSNotificationCenter.defaultCenter addObserverForName:YTKACEPreferencesDidChangeNotification
                                                        object:nil queue:nil
                                                    usingBlock:^(__unused NSNotification *note) {
            os_unfair_lock_lock(&YTKACETranslateLock);
            YTKACETranslateLoaded = NO;
            os_unfair_lock_unlock(&YTKACETranslateLock);
        }];
    });
}
