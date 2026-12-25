// Comment Translation Language: the Translate button on a comment uses the
// language picked in settings instead of the one YouTube chose.
//
// The server decides the language and sends it inside the button's command, as
// a base64 protobuf ("action"). The translate request returns whatever language
// that protobuf names, so it's swapped just before YouTube sends the request.
// The button's text ("Translate to English") is changed to match.
//
// YouTube leaves the button out on comments it thinks need no translation. With
// a language picked, comments in any other get it back: the button, its command
// and its state are all in YouTube's own layout, which only wants the data.
// Holding a comment offers Translate too, with a request of its own.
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
static BOOL YTKACETranslateHooked;
static NSString *YTKACETranslateCode;

// The picked language code, nil on Default. Every text node asks for this, also
// off the main thread, hence the cache and the lock.
static NSString *YTKACETranslateLanguage(void) {
    os_unfair_lock_lock(&YTKACETranslateLock);
    if (!YTKACETranslateLoaded) {
        YTKACETranslateLoaded = YES;
        id stored = YTKACEPreferenceObject(YTKACECommentTranslateLanguageKey);
        const BOOL picked = [stored isKindOfClass:NSString.class] && [stored length] != 0 &&
            [YTKACECommentTranslateCodes() containsObject:stored];
        YTKACETranslateCode = picked ? [stored copy] : nil;
    }
    NSString *language = YTKACETranslateCode;
    os_unfair_lock_unlock(&YTKACETranslateLock);
    return language;
}

// "Translate to Japanese", or just "Translate" on Default.
NSString *YTKACECommentTranslateTitle(void) {
    NSString *language = YTKACETranslateLanguage();
    if (language == nil) return YTKACELocalized(@"Translate");
    NSString *name = YTKACECommentTranslateNames()[[YTKACECommentTranslateCodes() indexOfObject:language]];
    return [NSString stringWithFormat:YTKACELocalized(@"Translate to %@"), YTKACELocalized(name)];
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

struct YTKACETranslateField {
    uint64_t number;
    bool nested;     // text or a message, at data
    uint64_t value;  // of a plain number
    size_t start, data, end;
};

// The field at offset, which moves past it. False at the end of the message or
// if the bytes aren't a valid one.
static bool YTKACETranslateNext(const std::string &message, size_t &offset, YTKACETranslateField &field) {
    field = {0, false, 0, offset, 0, 0};
    uint64_t key = 0;
    if (offset >= message.size() || !YTKACETranslateVarint(message, offset, key)) return false;
    field.number = key >> 3;
    field.data = offset;
    uint64_t length = 0;
    switch (key & 7) {
        case 0: if (!YTKACETranslateVarint(message, offset, field.value)) return false; break;
        case 1: length = 8; break;
        case 5: length = 4; break;
        case 2:
            if (!YTKACETranslateVarint(message, offset, length)) return false;
            field.nested = true;
            field.data = offset;
            break;
        default: return false;
    }
    if (length > message.size() - offset) return false;
    offset += (size_t)length;
    field.end = offset;
    return true;
}

static void YTKACETranslateAppendVarint(std::string &message, uint64_t value) {
    for (; value > 0x7f; value >>= 7) message.push_back((char)(value | 0x80));
    message.push_back((char)value);
}

static void YTKACETranslateAppendNumber(std::string &message, uint64_t number, uint64_t value) {
    YTKACETranslateAppendVarint(message, number << 3);
    YTKACETranslateAppendVarint(message, value);
}

static void YTKACETranslateAppendField(std::string &message, uint64_t number, const std::string &payload) {
    YTKACETranslateAppendVarint(message, number << 3 | 2);
    YTKACETranslateAppendVarint(message, payload.size());
    message += payload;
}

// The contents of a text or message field, empty if it isn't there.
static std::string YTKACETranslateRead(const std::string &message, uint64_t number) {
    YTKACETranslateField field;
    for (size_t offset = 0; YTKACETranslateNext(message, offset, field);) {
        if (field.number == number && field.nested) return message.substr(field.data, field.end - field.data);
    }
    return "";
}

static uint64_t YTKACETranslateReadNumber(const std::string &message, uint64_t number) {
    YTKACETranslateField field;
    for (size_t offset = 0; YTKACETranslateNext(message, offset, field);) {
        if (field.number == number && !field.nested) return field.value;
    }
    return 0;
}

static void YTKACETranslateRemove(std::string &message, uint64_t number) {
    YTKACETranslateField field;
    for (size_t offset = 0; YTKACETranslateNext(message, offset, field);) {
        if (field.number != number) continue;
        message.erase(field.start, field.end - field.start);
        offset = field.start;
    }
}

// Passes the contents of the first text or message field with this number to
// edit and puts the result back. False, with the message unchanged, if the
// field isn't there, edit declines, or the bytes aren't a valid message.
template <typename Edit>
static bool YTKACETranslateEditField(std::string &message, uint64_t number, Edit edit) {
    YTKACETranslateField field;
    for (size_t offset = 0; YTKACETranslateNext(message, offset, field);) {
        if (field.number != number || !field.nested) continue;
        std::string payload = message.substr(field.data, field.end - field.data);
        if (!edit(payload)) return false;
        std::string replacement;
        YTKACETranslateAppendField(replacement, number, payload);
        message.replace(field.start, field.end - field.start, replacement);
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

// Actions and entity keys are written as URL-safe base64 with escaped padding.
static NSString *YTKACETranslateEncode(const std::string &action) {
    NSString *encoded = [[NSData dataWithBytes:action.data() length:action.size()] base64EncodedStringWithOptions:0];
    return [[[encoded stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
        stringByReplacingOccurrencesOfString:@"/" withString:@"_"]
        stringByReplacingOccurrencesOfString:@"=" withString:@"%3D"];
}

static std::string YTKACETranslateDecode(NSString *text) {
    if (![text isKindOfClass:NSString.class]) return "";
    NSString *base64 = [[text.stringByRemovingPercentEncoding ?: text
        stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
        stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (base64.length % 4 != 0) base64 = [base64 stringByAppendingString:@"="];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    return data.length != 0 ? std::string((const char *)data.bytes, data.length) : "";
}

// The action with the picked language in it, or nil if it isn't a translation.
static NSString *YTKACETranslateAction(NSString *action, NSString *language) {
    std::string bytes = YTKACETranslateDecode(action);
    return YTKACETranslateSetLanguage(bytes, language.UTF8String) ? YTKACETranslateEncode(bytes) : nil;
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
    // Without the request hook the button would promise the wrong language.
    if (!YTKACETranslateHooked || YTKACETranslateLanguage() == nil ||
        ![value isKindOfClass:NSAttributedString.class]) return value;
    const NSRange range = YTKACETranslatePromptRange(value.string);
    if (range.location == NSNotFound || !YTKACEInTranslateButton(node)) return value;
    NSString *label = YTKACECommentTranslateTitle();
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

#pragma mark - Missing buttons

// The action YouTube's own button would send. The server puts the translation
// in the comment with this ID; with an empty one it only returns the text.
static std::string YTKACETranslateBuildAction(const std::string &identifier, const std::string &text,
                                              const std::string &language) {
    std::string run, content, parameters, action;
    YTKACETranslateAppendField(run, 1, text);
    YTKACETranslateAppendField(content, 1, run);
    YTKACETranslateAppendField(parameters, 2, identifier);
    YTKACETranslateAppendField(parameters, 3, content);
    YTKACETranslateAppendField(parameters, 4, language);
    YTKACETranslateAppendNumber(action, 1, 22);
    YTKACETranslateAppendField(action, 3, identifier);
    YTKACETranslateAppendField(action, 31, parameters);
    return action;
}

// An entity's key holds what it's about and its type in field 4. This turns a
// comment's key (40) into the one for its button's state (255: translating, see
// original), or returns "" for any other key.
static std::string YTKACETranslateStateKey(NSString *key) {
    const std::string bytes = YTKACETranslateDecode(key);
    std::string state;
    bool comment = false;
    YTKACETranslateField field;
    for (size_t offset = 0; YTKACETranslateNext(bytes, offset, field);) {
        if (field.number == 4 && !field.nested && field.value == 40) {
            YTKACETranslateAppendNumber(state, 4, 255);
            comment = true;
        } else {
            state.append(bytes, field.start, field.end - field.start);
        }
    }
    return comment ? YTKACETranslateEncode(state).UTF8String : "";
}

// False for comments without words, or in the picked language already.
static BOOL YTKACETranslateWorthwhile(NSString *text, NSString *language) {
    if ([text rangeOfCharacterFromSet:NSCharacterSet.letterCharacterSet].location == NSNotFound) return NO;
    const CFRange range = CFRangeMake(0, (CFIndex)MIN(text.length, (NSUInteger)1000));
    NSString *detected = CFBridgingRelease(CFStringTokenizerCopyBestStringLanguage((__bridge CFStringRef)text, range));
    return ![detected isEqualToString:language];
}

// What YouTube's comment layout looks for: 7 shows the button, 9 is its command
// and text, and 2.18 is the key of its state. A button from YouTube is kept.
static bool YTKACETranslateAddButton(std::string &comment, const std::string &state, NSString *language) {
    const std::string sent = YTKACETranslateRead(comment, 9);
    if (!sent.empty() && YTKACETranslateReadNumber(comment, 7) != 0) return false;
    const std::string properties = YTKACETranslateRead(comment, 2);
    const std::string identifier = YTKACETranslateRead(properties, 1);
    const std::string content = YTKACETranslateRead(YTKACETranslateRead(properties, 3), 1);
    NSString *text = [[NSString alloc] initWithBytes:content.data() length:content.size()
                                            encoding:NSUTF8StringEncoding];
    if (identifier.empty() || text.length == 0 || !YTKACETranslateWorthwhile(text, language)) return false;
    YTKACETranslateEditField(comment, 2, [&](std::string &fields) {
        if (!YTKACETranslateRead(fields, 18).empty()) return false;
        YTKACETranslateRemove(fields, 18);
        YTKACETranslateAppendField(fields, 18, state);
        return true;
    });
    YTKACETranslateRemove(comment, 7);
    YTKACETranslateAppendNumber(comment, 7, 1);
    if (!sent.empty()) return true;
    std::string endpoint, command, wrapper, button;
    YTKACETranslateAppendField(endpoint, 1, YTKACETranslateEncode(
        YTKACETranslateBuildAction(identifier, content, language.UTF8String)).UTF8String);
    YTKACETranslateAppendField(command, 65929205, endpoint);  // performCommentActionEndpoint
    YTKACETranslateAppendField(wrapper, 169495254, command);  // innertubeCommand
    YTKACETranslateAppendField(button, 1, wrapper);
    YTKACETranslateAppendField(button, 2, YTKACECommentTranslateTitle().UTF8String);
    YTKACETranslateRemove(comment, 9);
    YTKACETranslateAppendField(comment, 9, button);
    return true;
}

// Called for everything YouTube is about to store. Comments come as
// YTUnknownEntityModel, whose data is the comment as the server sent it.
id YTKACECommentWithTranslateButton(id entity) {
    static Class unknown;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ unknown = NSClassFromString(@"YTUnknownEntityModel"); });
    if (unknown == Nil || ![entity isKindOfClass:unknown] || !YTKACETranslateHooked) return entity;
    NSString *language = YTKACETranslateLanguage();
    if (language == nil) return entity;
    NSString *key = YTKACETranslateGet(entity, @"entityKey");
    const std::string state = YTKACETranslateStateKey(key);
    NSData *data = state.empty() ? nil : YTKACETranslateGet(entity, @"data");
    if (![data isKindOfClass:NSData.class] || data.length == 0) return entity;
    std::string comment((const char *)data.bytes, data.length);
    if (!YTKACETranslateAddButton(comment, state, language)) return entity;
    SEL create = NSSelectorFromString(@"entityWithEntityKey:entityData:");
    if (![unknown respondsToSelector:create]) return entity;
    return ((id (*)(id, SEL, id, id))objc_msgSend)(unknown, create, key,
        [NSData dataWithBytes:comment.data() length:comment.size()]) ?: entity;
}

// In the reply list each reply's layout is also given the state's key directly,
// in 28, and it's empty when YouTube left the button out. The comment shown is
// entity 1 of those listed next to it.
static const uint64_t YTKACETranslateReplyField = 203234692;

static bool YTKACETranslateSetReplyKey(std::string &layout) {
    const std::string entities = YTKACETranslateRead(YTKACETranslateRead(layout, 6), 188490103);
    std::string state;
    YTKACETranslateField field;
    for (size_t offset = 0; state.empty() && YTKACETranslateNext(entities, offset, field);) {
        if (field.number != 1 || !field.nested) continue;
        const std::string entity = entities.substr(field.data, field.end - field.data);
        if (YTKACETranslateReadNumber(entity, 2) != 1) continue;
        state = YTKACETranslateStateKey([NSString stringWithUTF8String:YTKACETranslateRead(entity, 1).c_str()]);
    }
    if (state.empty()) return false;
    return YTKACETranslateEditField(layout, 5, [&](std::string &model) {
        return YTKACETranslateEditField(model, YTKACETranslateReplyField, [&](std::string &reply) {
            if (!YTKACETranslateRead(reply, 28).empty()) return false;
            YTKACETranslateRemove(reply, 28);
            YTKACETranslateAppendField(reply, 28, state);
            return true;
        });
    });
}

static bool YTKACETranslateFillReplies(std::string &message, const std::string &tag, unsigned depth) {
    if (depth > 60) return false;
    bool changed = false;
    YTKACETranslateField field;
    for (size_t offset = 0; YTKACETranslateNext(message, offset, field);) {
        // 777 is most of the response: YouTube's layouts, and the comments themselves.
        if (!field.nested || (depth == 0 && field.number == 777) ||
            memmem(message.data() + field.data, field.end - field.data, tag.data(), tag.size()) == NULL) continue;
        std::string payload = message.substr(field.data, field.end - field.data);
        bool filled = YTKACETranslateFillReplies(payload, tag, depth + 1);
        if (field.number == 168777401 && YTKACETranslateSetReplyKey(payload)) filled = true;
        if (!filled) continue;
        std::string replacement;
        YTKACETranslateAppendField(replacement, field.number, payload);
        message.replace(field.start, field.end - field.start, replacement);
        offset = field.start + replacement.size();
        changed = true;
    }
    return changed;
}

// Called with every watch and browse response before YouTube reads it.
NSData *YTKACEResponseWithTranslateKeys(NSData *data) {
    if (data.length == 0 || !YTKACETranslateHooked || YTKACETranslateLanguage() == nil) return data;
    std::string tag;
    YTKACETranslateAppendVarint(tag, YTKACETranslateReplyField << 3 | 2);
    if (memmem(data.bytes, data.length, tag.data(), tag.size()) == NULL) return data;
    std::string message((const char *)data.bytes, data.length);
    if (!YTKACETranslateFillReplies(message, tag, 0)) return data;
    return [NSData dataWithBytes:message.data() length:message.size()];
}

#pragma mark - Holding a comment

static id YTKACETranslateValue(id json, NSArray<NSString *> *path) {
    for (NSString *key in path) json = [json isKindOfClass:NSDictionary.class] ? json[key] : nil;
    return json;
}

static NSString *YTKACETranslateResult(NSData *data) {
    id json = data.length != 0 ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSArray *mutations = YTKACETranslateValue(json, @[@"frameworkUpdates", @"entityBatchUpdate", @"mutations"]);
    if (![mutations isKindOfClass:NSArray.class]) return nil;
    for (id mutation in mutations) {
        NSString *text = YTKACETranslateValue(mutation,
            @[@"payload", @"commentEntityPayload", @"translatedContent", @"content"]);
        if ([text isKindOfClass:NSString.class] && text.length != 0) return text;
    }
    return nil;
}

// Sent without the account. The text is all YouTube needs to translate it.
static void YTKACETranslateFetch(NSString *text, void (^done)(NSString *translation)) {
    NSString *language = YTKACETranslateLanguage() ?: YTKACEYouTubeRequestLanguage();
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    const std::string action = YTKACETranslateBuildAction(
        "", std::string((const char *)utf8.bytes, utf8.length), language.UTF8String);
    NSDictionary *client = @{
        @"clientName": @"IOS",
        @"clientVersion": NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"21.51.1",
        @"hl": YTKACEYouTubeRequestLanguage(),
        @"gl": @"US"
    };
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:
        @"https://youtubei.googleapis.com/youtubei/v1/comment/perform_comment_action"
        @"?prettyPrint=false&fields=frameworkUpdates"]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 15;
    request.HTTPShouldHandleCookies = NO;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:
        @{@"context": @{@"client": client}, @"actions": @[YTKACETranslateEncode(action)]} options:0 error:nil];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSString *translation = YTKACETranslateResult(data);
        YTKACEDebugLog(@"comments", @"held comment to %@ http=%ld translated=%d error=%ld", language,
                       [response isKindOfClass:NSHTTPURLResponse.class]
                           ? (long)((NSHTTPURLResponse *)response).statusCode : 0L,
                       translation != nil, (long)error.code);
        dispatch_async(dispatch_get_main_queue(), ^{ done(translation); });
    }] resume];
}

void YTKACETranslateComment(NSString *text, UIViewController *controller) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:YTKACECommentTranslateTitle()
        message:YTKACELocalized(@"Translating…") preferredStyle:UIAlertControllerStyleAlert];
    __block NSString *result = nil;
    UIAlertAction *copy = [UIAlertAction actionWithTitle:YTKACELocalized(@"Copy")
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
            if (result != nil) UIPasteboard.generalPasteboard.string = result;
        }];
    copy.enabled = NO;
    [alert addAction:copy];
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Close")
        style:UIAlertActionStyleCancel handler:nil]];
    [controller presentViewController:alert animated:YES completion:nil];
    __weak UIAlertController *shown = alert;
    YTKACETranslateFetch(text, ^(NSString *translation) {
        result = translation;
        copy.enabled = translation != nil;
        shown.message = translation ?: [NSString stringWithFormat:@"%@\n%@",
            YTKACELocalized(@"Couldn't translate this comment."),
            YTKACELocalized(@"Check your connection and try again.")];
    });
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
        [NSNotificationCenter.defaultCenter addObserverForName:YTKACEPreferencesDidChangeNotification
                                                        object:nil queue:nil
                                                    usingBlock:^(__unused NSNotification *note) {
            os_unfair_lock_lock(&YTKACETranslateLock);
            YTKACETranslateLoaded = NO;
            os_unfair_lock_unlock(&YTKACETranslateLock);
        }];
        YTKACETranslateHooked = YTKACETranslateHook(@"YTCommentServiceImpl",
            @"performCommentActionWithEndpoint:csn:clickTrackingParams:innerTubeResponseBlock:errorBlock:",
            "v56@0:8@16@24@32@?40@?48", (IMP)YTKACEPerformCommentAction, &OriginalPerformCommentAction);
        if (!YTKACETranslateHooked) return;
        YTKACETranslateHook(@"ELMTextNode", @"setElement:", "v24@0:8@16",
                            (IMP)YTKACETranslateSetElement, &OriginalTranslateSetElement);
        YTKACETranslateHook(@"ELMTextNode", @"didLoad", "v16@0:8",
                            (IMP)YTKACETranslateDidLoad, &OriginalTranslateDidLoad);
    });
}
