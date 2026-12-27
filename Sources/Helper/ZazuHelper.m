#import <Foundation/Foundation.h>
#include <dlfcn.h>
#import <objc/message.h>
#include <sys/stat.h>
#include <math.h>

static NSString *const kDir = @"/private/var/tmp/com.apple.messages/zazu-bridge";
static NSString *const kVersion = @"1";
static dispatch_source_t gWatch;
static dispatch_source_t gBeat;
static dispatch_source_t gShare;
static NSArray *gSharing;
static BOOL gLocation;

static NSString *path(NSString *name) { return [kDir stringByAppendingPathComponent:name]; }

static void writeJSON(NSString *file, NSDictionary *body) {
    if (![NSJSONSerialization isValidJSONObject:body]) body = @{@"ok": @NO, @"error": @"bad_reply", @"id": body[@"id"] ?: @""};
    NSData *data = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!data) return;
    NSString *tmp = [file stringByAppendingString:@".tmp"];
    if ([data writeToFile:tmp atomically:NO]) rename(tmp.fileSystemRepresentation, file.fileSystemRepresentation);
}

static double nowMs(void) { return NSDate.date.timeIntervalSince1970 * 1000; }

static id callObj(id t, NSString *name, id arg, BOOL hasArg) {
    SEL s = NSSelectorFromString(name);
    if (!t || ![t respondsToSelector:s]) return nil;
    NSMethodSignature *sig = [t methodSignatureForSelector:s];
    if (sig.numberOfArguments != (hasArg ? 3 : 2)) return nil;
    char r = sig.methodReturnType[0];
    if (r == '@') return hasArg ? ((id (*)(id, SEL, id))objc_msgSend)(t, s, arg) : ((id (*)(id, SEL))objc_msgSend)(t, s);
    if (r == 'B' || r == 'c') return @(hasArg ? ((BOOL (*)(id, SEL, id))objc_msgSend)(t, s, arg) : ((BOOL (*)(id, SEL))objc_msgSend)(t, s));
    if (r == 'd' && !hasArg) return @(((double (*)(id, SEL))objc_msgSend)(t, s));
    if ((r == 'q' || r == 'Q' || r == 'i' || r == 'I') && !hasArg) return @(((long long (*)(id, SEL))objc_msgSend)(t, s));
    return nil;
}
static id get(id t, NSString *name) { return callObj(t, name, nil, NO); }
static id get1(id t, NSString *name, id arg) { return callObj(t, name, arg, YES); }

static BOOL callVoid(id t, NSString *name, BOOL hasArg, BOOL arg) {
    SEL s = NSSelectorFromString(name);
    if (!t || ![t respondsToSelector:s]) return NO;
    NSMethodSignature *sig = [t methodSignatureForSelector:s];
    if (sig.numberOfArguments != (hasArg ? 3 : 2) || sig.methodReturnType[0] != 'v') return NO;
    if (hasArg) {
        char a = [sig getArgumentTypeAtIndex:2][0];
        if (a != 'c' && a != 'B') return NO;
        ((void (*)(id, SEL, BOOL))objc_msgSend)(t, s, arg);
    } else {
        ((void (*)(id, SEL))objc_msgSend)(t, s);
    }
    return YES;
}

static BOOL callVoidObj(id t, NSString *name, id arg) {
    SEL s = NSSelectorFromString(name);
    if (!t || !arg || ![t respondsToSelector:s]) return NO;
    NSMethodSignature *sig = [t methodSignatureForSelector:s];
    if (sig.numberOfArguments != 3 || sig.methodReturnType[0] != 'v' || [sig getArgumentTypeAtIndex:2][0] != '@') return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(t, s, arg);
    return YES;
}

static NSAttributedString *partText(NSString *text) {
    return [[NSAttributedString alloc] initWithString:text attributes:@{@"__kIMMessagePartAttributeName": @0}];
}

static id chatFor(NSString *handle) {
    if (![handle isKindOfClass:NSString.class] || handle.length < 3 || handle.length > 64) return nil;
    id registry = get(NSClassFromString(@"IMChatRegistry"), @"sharedInstance");
    id chat = get1(registry, @"existingChatWithChatIdentifier:", handle);
    return chat;
}

static NSDictionary *location(NSString *handle) {
    if (![handle isKindOfClass:NSString.class] || handle.length < 3 || handle.length > 64) return @{@"ok": @NO, @"error": @"bad_handle"};
    id session = get(NSClassFromString(@"IMFMFSession"), @"sharedInstance");
    id fmHandle = get1(NSClassFromString(@"IMFindMyHandle"), @"handleWithIdentifier:", handle);
    if (!session || !fmHandle) return @{@"ok": @NO, @"error": @"no_session"};
    NSMutableDictionary *out = [@{@"ok": @YES} mutableCopy];
    id friends = get(get(session, @"fmlSession"), @"cachedFriendsSharingLocationsWithMe");
    out[@"listLoaded"] = @(friends != nil);
    id sharing = get1(session, @"findMyHandleIsSharingLocationWithMe:", fmHandle);
    out[@"sharing"] = sharing ?: NSNull.null;
    if (![sharing boolValue]) { out[@"found"] = @NO; return out; }
    id loc = get(get1(session, @"findMyLocationForFindMyHandle:", fmHandle), @"fmlLocation");
    id chat = loc ? nil : chatFor(handle);
    if (chat) {
        id recipient = get(chat, @"recipient");
        if (recipient) loc = get(get1(session, @"findMyLocationForHandleOrSibling:", recipient), @"fmlLocation");
    }
    if (!loc) { out[@"found"] = @NO; return out; }
    double lat = [get(loc, @"latitude") doubleValue], lng = [get(loc, @"longitude") doubleValue];
    double acc = [get(loc, @"horizontalAccuracy") doubleValue];
    id ts = get(loc, @"timestamp");
    double at = [ts isKindOfClass:NSDate.class] ? [ts timeIntervalSince1970] : [ts doubleValue];
    if (at > 1e11) at /= 1000;
    if (!isfinite(lat) || !isfinite(lng) || fabs(lat) > 90 || fabs(lng) > 180 || (lat == 0 && lng == 0)) {
        out[@"found"] = @NO;
        return out;
    }
    if (!isfinite(acc)) acc = -1;
    out[@"found"] = @YES;
    out[@"lat"] = @(lat);
    out[@"lng"] = @(lng);
    out[@"accuracyM"] = @(acc);
    out[@"atMs"] = @((long long)(at * 1000));
    id place = get(loc, @"address");
    NSArray *lines = get(place, @"formattedAddressLines");
    if ([lines isKindOfClass:NSArray.class] && lines.count) out[@"address"] = [lines componentsJoinedByString:@", "];
    for (NSString *key in @[@"streetAddress", @"streetName", @"locality", @"stateCode"]) {
        id v = get(place, key);
        if ([v isKindOfClass:NSString.class] && [v length] > 0 && [v length] <= 120) out[key] = v;
    }
    if ([lines isKindOfClass:NSArray.class] && lines.count && [lines[0] isKindOfClass:NSString.class] &&
        [lines[0] length] > 0 && [lines[0] length] <= 120) out[@"firstLine"] = lines[0];
    return out;
}

static NSDictionary *refresh(NSString *handle) {
    if (![handle isKindOfClass:NSString.class] || handle.length < 3 || handle.length > 64) return @{@"ok": @NO, @"error": @"bad_handle"};
    id session = get(NSClassFromString(@"IMFMFSession"), @"sharedInstance");
    id fmHandle = get1(NSClassFromString(@"IMFindMyHandle"), @"handleWithIdentifier:", handle);
    if (!session || !fmHandle) return @{@"ok": @NO, @"error": @"no_session"};
    if (![get1(session, @"findMyHandleIsSharingLocationWithMe:", fmHandle) boolValue]) return @{@"ok": @YES, @"done": @NO, @"why": @"not_sharing"};
    id chat = chatFor(handle);
    if (!chat) return @{@"ok": @YES, @"done": @NO, @"why": @"no_chat"};
    if (!callVoidObj(session, @"refreshLocationForChat:", chat)) return @{@"ok": @YES, @"done": @NO, @"why": @"no_api"};
    return @{@"ok": @YES, @"done": @YES};
}

static NSDictionary *track(NSDictionary *req) {
    NSString *handle = req[@"handle"];
    if (![handle isKindOfClass:NSString.class] || handle.length < 3 || handle.length > 64) return @{@"ok": @NO, @"error": @"bad_handle"};
    id session = get(NSClassFromString(@"IMFMFSession"), @"sharedInstance");
    id fmHandle = get1(NSClassFromString(@"IMFindMyHandle"), @"handleWithIdentifier:", handle);
    if (!session || !fmHandle) return @{@"ok": @NO, @"error": @"no_session"};
    BOOL stop = [req[@"stop"] boolValue];
    if (!stop && ![get1(session, @"findMyHandleIsSharingLocationWithMe:", fmHandle) boolValue])
        return @{@"ok": @YES, @"done": @NO, @"why": @"not_sharing"};
    id chat = chatFor(handle);
    if (!chat) return @{@"ok": @YES, @"done": @NO, @"why": @"no_chat"};
    NSString *sel = stop ? @"stopTrackingLocationForChat:" : @"startTrackingLocationForChat:";
    if (!callVoidObj(session, sel, chat)) return @{@"ok": @YES, @"done": @NO, @"why": @"no_api"};
    return @{@"ok": @YES, @"done": @YES};
}

static NSDictionary *sharingList(void) {
    id session = get(NSClassFromString(@"IMFMFSession"), @"sharedInstance");
    if (!session) return @{@"ok": @NO, @"error": @"no_session"};
    id friends = get(get(session, @"fmlSession"), @"cachedFriendsSharingLocationsWithMe");
    id list = get(session, @"findMyHandlesSharingLocationWithMe");
    NSMutableArray *ids = [NSMutableArray array];
    if ([list conformsToProtocol:@protocol(NSFastEnumeration)]) {
        for (id h in (id<NSFastEnumeration>)list) {
            id i = get(h, @"identifier");
            if ([i isKindOfClass:NSString.class] && [i length] <= 64) [ids addObject:i];
        }
    }
    return @{@"ok": @YES, @"listLoaded": @(friends != nil && list != nil), @"handles": ids};
}

static void watchSharing(void) {
    NSDictionary *now = sharingList();
    if (![now[@"listLoaded"] boolValue]) return;
    NSArray *ids = [now[@"handles"] sortedArrayUsingSelector:@selector(compare:)];
    if (gSharing && [gSharing isEqualToArray:ids]) return;
    gSharing = ids;
    writeJSON(path(@"sharing.json"), @{@"at": @(nowMs())});
}

static id messageIn(id chat, id guid) {
    if (![guid isKindOfClass:NSString.class] || [guid length] < 8 || [guid length] > 80) return nil;
    id found = get1(chat, @"messageForGUID:", guid);
    if (found) return found;
    SEL upTo = NSSelectorFromString(@"loadMessagesUpToGUID:limit:");
    if (![chat respondsToSelector:upTo]) return nil;
    NSMethodSignature *sig = [chat methodSignatureForSelector:upTo];
    char lim = sig.numberOfArguments == 4 ? [sig getArgumentTypeAtIndex:3][0] : 0;
    if (sig.numberOfArguments != 4 || sig.methodReturnType[0] != '@' || [sig getArgumentTypeAtIndex:2][0] != '@' ||
        (lim != 'Q' && lim != 'q')) return nil;
    (void)((id (*)(id, SEL, id, unsigned long long))objc_msgSend)(chat, upTo, guid, 200);
    for (int i = 0; i < 10 && !found; i++) {
        found = get1(chat, @"messageForGUID:", guid);
        if (!found) [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }
    return found;
}

static id partItemFor(id chat, id orig) {
    NSArray *items = get1(chat, @"chatItemsForMessages:", @[orig]);
    if (![items isKindOfClass:NSArray.class]) return nil;
    for (id it in items) if ([NSStringFromClass([it class]) containsString:@"MessagePartChatItem"]) return it;
    return nil;
}

typedef id (*InitQ)(__attribute__((ns_consumed)) id, SEL, long long) __attribute__((ns_returns_retained));
typedef id (*InitSender)(__attribute__((ns_consumed)) id, SEL, id, id, id) __attribute__((ns_returns_retained));
typedef id (*InitSenderGuid)(__attribute__((ns_consumed)) id, SEL, id, id, id, NSRange, id, id) __attribute__((ns_returns_retained));

static NSDictionary *tapback(NSDictionary *req) {
    id chat = chatFor(req[@"handle"]);
    if (!chat) return @{@"ok": @YES, @"found": @NO, @"why": @"no_chat"};
    id guid = req[@"guid"];
    if (![guid isKindOfClass:NSString.class] || [guid length] < 8 || [guid length] > 80) return @{@"ok": @YES, @"found": @NO, @"why": @"bad_guid"};
    id orig = messageIn(chat, guid);
    id part = orig ? partItemFor(chat, orig) : nil;
    long long type = [req[@"type"] isKindOfClass:NSNumber.class] ? [req[@"type"] longLongValue] : 0;
    id tb = nil;
    if (type >= 2000 && type <= 2005) {
        Class C = NSClassFromString(@"IMClassicTapback");
        SEL s = NSSelectorFromString(@"initWithAssociatedMessageType:");
        if (![C instancesRespondToSelector:s]) return @{@"ok": @YES, @"found": @YES, @"done": @NO, @"why": @"no_api"};
        tb = ((InitQ)objc_msgSend)([C alloc], s, type);
    } else {
        return @{@"ok": @YES, @"found": @YES, @"done": @NO, @"why": @"bad_tapback"};
    }
    if (!tb) return @{@"ok": @YES, @"found": @YES, @"done": @NO, @"why": @"no_tapback"};
    Class S = NSClassFromString(@"IMTapbackSender");
    id sender = nil;
    if (part) {
        SEL init = NSSelectorFromString(@"initWithTapback:chat:messagePartChatItem:");
        if (![S instancesRespondToSelector:init]) return @{@"ok": @YES, @"found": @YES, @"done": @NO, @"why": @"no_api"};
        sender = ((InitSender)objc_msgSend)([S alloc], init, tb, chat, part);
    } else {
        SEL init = NSSelectorFromString(@"initWithTapback:chat:messageGUID:messagePartRange:messageSummaryInfo:threadIdentifier:");
        if (![S instancesRespondToSelector:init]) return @{@"ok": @YES, @"found": @NO, @"why": @"no_api"};
        long long len = [req[@"partLength"] isKindOfClass:NSNumber.class] ? [req[@"partLength"] longLongValue] : 0;
        if (len < 1 || len > 4000) len = 1;
        id summary = get1(tb, @"adjustMessageSummaryInfoForSending:", @{});
        if (![summary isKindOfClass:NSDictionary.class]) summary = @{};
        sender = ((InitSenderGuid)objc_msgSend)([S alloc], init, tb, chat, guid, NSMakeRange(0, (NSUInteger)len), summary, nil);
    }
    SEL send = NSSelectorFromString(@"send");
    if (!sender || ![sender respondsToSelector:send]) return @{@"ok": @YES, @"found": @YES, @"done": @NO, @"why": @"no_send"};
    ((void (*)(id, SEL))objc_msgSend)(sender, send);
    return @{@"ok": @YES, @"found": @YES, @"done": @YES};
}

@interface ZazuLinkCard : NSObject <NSSecureCoding>
@property (nonatomic, strong) id metadata;
@end

@implementation ZazuLinkCard
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.metadata forKey:@"richLinkMetadata"];
    [coder encodeBool:NO forKey:@"richLinkIsPlaceholder"];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) _metadata = [coder decodeObjectForKey:@"richLinkMetadata"];
    return self;
}
@end

static NSURL *cardURL(id value) {
    if (![value isKindOfClass:NSString.class] || [value length] < 8 || [value length] > 2000) return nil;
    NSURLComponents *c = [NSURLComponents componentsWithString:value];
    if (!c || !c.host.length || c.user.length || c.password.length) return nil;
    if (![c.scheme.lowercaseString isEqualToString:@"https"] && ![c.scheme.lowercaseString isEqualToString:@"http"]) return nil;
    return c.URL;
}

static NSData *cardPayload(id metadata) {
    ZazuLinkCard *card = [ZazuLinkCard new];
    card.metadata = metadata;
    @try {
        NSKeyedArchiver *a = [[NSKeyedArchiver alloc] initRequiringSecureCoding:YES];
        [a setClassName:@"RichLink" forClass:ZazuLinkCard.class];
        [a encodeObject:card forKey:NSKeyedArchiveRootObjectKey];
        [a finishEncoding];
        NSData *d = a.error ? nil : a.encodedData;
        return d.length > 0 && d.length <= 65536 ? d : nil;
    } @catch (NSException *e) {
        return nil;
    }
}

typedef id (*InitBalloon)(__attribute__((ns_consumed)) id, SEL, id, id, id, id, id, unsigned long long, id, id, id, id,
                          id, id, id, long long, long long, id) __attribute__((ns_returns_retained));

static NSDictionary *linkCard(NSDictionary *req) {
    id chat = chatFor(req[@"handle"]);
    if (!chat) return @{@"ok": @YES, @"done": @NO, @"why": @"no_chat"};
    id service = get(get(chat, @"account"), @"serviceName");
    if (![service isKindOfClass:NSString.class] || ![service isEqualToString:@"iMessage"])
        return @{@"ok": @YES, @"done": @NO, @"why": @"not_imessage"};
    NSURL *url = cardURL(req[@"url"]);
    if (!url || ![url.absoluteString isEqualToString:req[@"url"]]) return @{@"ok": @YES, @"done": @NO, @"why": @"bad_url"};
    NSString *title = req[@"title"];
    NSMutableCharacterSet *controls = [NSMutableCharacterSet characterSetWithRange:NSMakeRange(0, 0x20)];
    [controls addCharactersInRange:NSMakeRange(0x7F, 0x21)];
    if (![title isKindOfClass:NSString.class] || title.length == 0 || title.length > 300 ||
        [title rangeOfCharacterFromSet:controls].location != NSNotFound)
        return @{@"ok": @YES, @"done": @NO, @"why": @"bad_title"};
    Class LP = NSClassFromString(@"LPLinkMetadata");
    Class M = NSClassFromString(@"IMMessage");
    SEL make = NSSelectorFromString(@"initWithSender:time:text:messageSubject:fileTransferGUIDs:flags:error:guid:subject:"
                                    @"balloonBundleID:payloadData:expressiveSendStyleID:threadIdentifier:scheduleType:"
                                    @"scheduleState:messageSummaryInfo:");
    if (!LP || ![M instancesRespondToSelector:make]) return @{@"ok": @YES, @"done": @NO, @"why": @"no_api"};
    NSMethodSignature *sig = [M instanceMethodSignatureForSelector:make];
    if (sig.numberOfArguments != 18) return @{@"ok": @YES, @"done": @NO, @"why": @"no_api"};
    char t15 = [sig getArgumentTypeAtIndex:15][0], t16 = [sig getArgumentTypeAtIndex:16][0];
    if (sig.methodReturnType[0] != '@' || [sig getArgumentTypeAtIndex:7][0] != 'Q' ||
        (t15 != 'q' && t15 != 'Q') || (t16 != 'q' && t16 != 'Q'))
        return @{@"ok": @YES, @"done": @NO, @"why": @"no_api"};
    id metadata = [LP new];
    @try {
        [metadata setValue:url forKey:@"URL"];
        [metadata setValue:url forKey:@"originalURL"];
        [metadata setValue:title forKey:@"title"];
    } @catch (NSException *e) {
        return @{@"ok": @YES, @"done": @NO, @"why": @"no_metadata"};
    }
    NSData *payload = cardPayload(metadata);
    if (!payload) return @{@"ok": @YES, @"done": @NO, @"why": @"no_payload"};
    NSString *text = url.absoluteString;
    NSRange all = NSMakeRange(0, text.length);
    NSMutableAttributedString *body = [partText(text) mutableCopy];
    [body addAttribute:@"__kIMLinkAttributeName" value:url range:all];
    [body addAttribute:@"__kIMLinkIsRichLinkAttributeName" value:@YES range:all];
    [body addAttribute:@"NSLink" value:url range:all];
    NSDictionary *summary = @{@"enc": @YES, @"eogcd": @3, @"ust": @YES};
    id msg = ((InitBalloon)objc_msgSend)([M alloc], make, nil, [NSDate date], body, nil, @[], 0x100005ULL,
                                         nil, nil, nil, @"com.apple.messages.URLBalloonProvider", payload, nil, nil, 0, 0,
                                         summary);
    if (!msg) return @{@"ok": @YES, @"done": @NO, @"why": @"no_message"};
    if (!callVoidObj(chat, @"sendMessage:", msg)) return @{@"ok": @YES, @"done": @NO, @"why": @"no_send"};
    id guid = get(msg, @"guid");
    return @{@"ok": @YES, @"done": @YES, @"guid": [guid isKindOfClass:NSString.class] ? guid : @""};
}

extern BOOL zazu_request_stamped(id card);
extern id zazu_request_with_id(id bare, NSString *rid);
extern void zazu_ask_card(NSString *handle, NSString *from, id bare, void (^done)(id card, NSString *why));
extern void zazu_fml_stream(NSString *handle, double seconds, long long newerThanMs,
                            void (^done)(NSDictionary *got));

static NSMutableDictionary *gFmlReads;

static NSDictionary *fmlLiveCmd(NSDictionary *req) {
    NSString *handle = req[@"handle"];
    if (![handle isKindOfClass:NSString.class] || handle.length < 3 || handle.length > 64) return @{@"ok": @NO, @"error": @"bad_handle"};
    id session = get(NSClassFromString(@"IMFMFSession"), @"sharedInstance");
    id fmHandle = get1(NSClassFromString(@"IMFindMyHandle"), @"handleWithIdentifier:", handle);
    if (!session || !fmHandle) return @{@"ok": @NO, @"error": @"no_session"};
    if (![get1(session, @"findMyHandleIsSharingLocationWithMe:", fmHandle) boolValue])
        return @{@"ok": @YES, @"done": @NO, @"why": @"not_sharing"};
    double seconds = [req[@"seconds"] isKindOfClass:NSNumber.class] ? [req[@"seconds"] doubleValue] : 20;
    if (seconds < 1 || seconds > 60) return @{@"ok": @NO, @"error": @"bad_seconds"};
    if (!gFmlReads) gFmlReads = [NSMutableDictionary dictionary];
    double asked = nowMs();
    gFmlReads[handle] = @{@"askedMs": @(asked), @"pending": @YES};
    long long newer = [req[@"newerThanMs"] isKindOfClass:NSNumber.class] ? [req[@"newerThanMs"] longLongValue] : 0;
    zazu_fml_stream(handle, seconds, newer, ^(NSDictionary *got) {
        NSMutableDictionary *d = [got mutableCopy];
        d[@"askedMs"] = @(asked);
        if ([gFmlReads[handle][@"askedMs"] doubleValue] == asked) gFmlReads[handle] = d;
    });
    return @{@"ok": @YES, @"done": @YES, @"askedMs": @(asked)};
}

static NSDictionary *fmlLiveStatus(NSDictionary *req) {
    NSString *handle = req[@"handle"];
    if (![handle isKindOfClass:NSString.class]) return @{@"ok": @NO, @"error": @"bad_handle"};
    id session = get(NSClassFromString(@"IMFMFSession"), @"sharedInstance");
    id fmHandle = get1(NSClassFromString(@"IMFindMyHandle"), @"handleWithIdentifier:", handle);
    if (![get1(session, @"findMyHandleIsSharingLocationWithMe:", fmHandle) boolValue]) {
        [gFmlReads removeObjectForKey:handle];
        return @{@"ok": @YES, @"done": @NO, @"why": @"not_sharing"};
    }
    NSDictionary *d = gFmlReads[handle];
    if (!d) return @{@"ok": @YES, @"done": @NO, @"why": @"none"};
    NSMutableDictionary *out = [d mutableCopy];
    out[@"ok"] = @YES;
    out[@"done"] = @(![d[@"pending"] boolValue]);
    return out;
}

static id bareRequest(void) {
    if (!NSClassFromString(@"MSMessage")) dlopen("/System/iOSSupport/System/Library/Frameworks/Messages.framework/Messages", RTLD_LAZY);
    if (![NSClassFromString(@"MSMessage") respondsToSelector:NSSelectorFromString(@"findMyLocationRequestMessage")])
        dlopen("/System/iOSSupport/System/Library/PrivateFrameworks/FindMyUICore.framework/FindMyUICore", RTLD_LAZY);
    return get(NSClassFromString(@"MSMessage"), @"findMyLocationRequestMessage");
}

static NSDictionary *sendCard(id chat, id card, BOOL dry) {
    if (!card || !zazu_request_stamped(card)) return @{@"ok": @YES, @"done": @NO, @"why": @"no_stamp"};
    id layout = get(card, @"layout");
    if (callVoidObj(layout, @"setCaption:", @"")) callVoidObj(card, @"setLayout:", layout);
    NSString *__strong *waldo = (NSString *__strong *)dlsym(RTLD_DEFAULT, "IMBalloonBundleIdentifierWaldo");
    if (!waldo || ![*waldo isKindOfClass:NSString.class]) return @{@"ok": @YES, @"done": @NO, @"why": @"no_bundle_id"};
    Class C = NSClassFromString(@"CKComposition");
    SEL mk = NSSelectorFromString(@"compositionWithMSMessage:appExtensionIdentifier:");
    if (![C respondsToSelector:mk]) return @{@"ok": @YES, @"done": @NO, @"why": @"no_composition_api"};
    id comp = ((id (*)(id, SEL, id, id))objc_msgSend)(C, mk, card, *waldo);
    id list = get(NSClassFromString(@"CKConversationList"), @"sharedConversationList");
    id conv = get1(list, @"conversationForExistingChat:", chat);
    if (!comp || !conv) return @{@"ok": @YES, @"done": @NO, @"why": comp ? @"no_conversation" : @"no_composition"};
    NSMutableDictionary *out = [@{@"ok": @YES} mutableCopy];
    id msgs = get1(conv, @"messagesFromComposition:", comp);
    if (![msgs isKindOfClass:NSArray.class] || [msgs count] == 0 || [msgs count] > 3) {
        out[@"done"] = @NO; out[@"why"] = @"no_messages"; return out;
    }
    id bundle = get(msgs[0], @"balloonBundleID"), data = get(msgs[0], @"payloadData");
    BOOL isCard = [msgs count] == 1 && [bundle isKindOfClass:NSString.class] && [bundle length] > 0 &&
        [data isKindOfClass:NSData.class] && [data length] > 0;
    if (dry || !isCard) { out[@"done"] = @NO; out[@"why"] = isCard ? @"dry_ok" : @"not_a_card"; return out; }
    SEL send = NSSelectorFromString(@"sendMessage:newComposition:");
    if (![conv respondsToSelector:send]) { out[@"done"] = @NO; out[@"why"] = @"no_send"; return out; }
    ((void (*)(id, SEL, id, BOOL))objc_msgSend)(conv, send, msgs[0], NO);
    id guid = get(msgs[0], @"guid");
    out[@"done"] = @YES;
    out[@"guid"] = [guid isKindOfClass:NSString.class] ? guid : @"";
    return out;
}

static NSDictionary *gAsk;
static BOOL gAskBusy;

static NSDictionary *shareName(NSDictionary *req) {
    NSString *handle = req[@"handle"];
    if (![handle isKindOfClass:NSString.class] || handle.length < 3 || handle.length > 64) return @{@"ok": @NO, @"error": @"bad_handle"};
    id ctl = get(NSClassFromString(@"IMNicknameController"), @"sharedInstance");
    SEL allow = NSSelectorFromString(@"allowHandlesForNicknameSharing:fromHandle:forceSend:");
    if (!ctl || ![ctl respondsToSelector:allow]) return @{@"ok": @YES, @"done": @NO, @"why": @"no_api"};
    BOOL (^isAllowed)(void) = ^BOOL {
        id list = get(ctl, @"allowListedHandlesForSharing");
        return [list isKindOfClass:NSSet.class] && [list containsObject:handle];
    };
    NSMethodSignature *sig = [ctl methodSignatureForSelector:allow];
    if (sig.numberOfArguments != 5 || ([sig getArgumentTypeAtIndex:4][0] != 'c' && [sig getArgumentTypeAtIndex:4][0] != 'B'))
        return @{@"ok": @YES, @"done": @NO, @"why": @"no_api"};
    BOOL already = isAllowed();
    BOOL hasName = get(ctl, @"personalNickname") != nil;
    id chat = chatFor(handle);
    NSString *from = chat ? get(chat, @"lastAddressedHandleID") : nil;
    if (from && (![from isKindOfClass:NSString.class] || from.length < 3 || from.length > 64)) from = nil;
    NSMutableDictionary *out = [@{@"ok": @YES} mutableCopy];
    if (!hasName) { out[@"done"] = @NO; out[@"why"] = @"no_name_set"; return out; }
    if (!from) { out[@"done"] = @NO; out[@"why"] = @"no_from"; return out; }
    if (already) { out[@"done"] = @NO; out[@"why"] = @"already"; return out; }
    ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(ctl, allow, @[handle], from, YES);
    out[@"done"] = @YES;
    return out;
}

static NSDictionary *askCardCmd(NSDictionary *req) {
    NSString *handle = req[@"handle"];
    id chat = chatFor(handle);
    if (!chat) return @{@"ok": @YES, @"done": @NO, @"why": @"no_chat"};
    id bare = bareRequest();
    if (!bare) return @{@"ok": @YES, @"done": @NO, @"why": @"no_card_api"};
    NSString *from = get(chat, @"lastAddressedHandleID");
    if (from && (![from isKindOfClass:NSString.class] || from.length < 3 || from.length > 64)) from = nil;
    if (!from) return @{@"ok": @YES, @"done": @NO, @"why": @"no_from"};
    if ([req[@"dry"] boolValue]) {
        return sendCard(chat, zazu_request_with_id(bare, [@"DRY-" stringByAppendingString:NSUUID.UUID.UUIDString]), YES);
    }
    if (gAskBusy) return @{@"ok": @YES, @"done": @NO, @"why": @"busy"};
    gAskBusy = YES;
    gAsk = @{@"state": @"asking"};
    zazu_ask_card(handle, from, bare, ^(id card, NSString *why) {
        NSMutableDictionary *r = [(card ? sendCard(chatFor(handle), card, NO) : @{@"done": @NO, @"why": why ?: @"no_card"}) mutableCopy];
        r[@"state"] = @"finished";
        gAsk = r;
        gAskBusy = NO;
    });
    return @{@"ok": @YES, @"done": @YES, @"started": @YES};
}

static NSDictionary *fmlRefresh(NSDictionary *req) {
    NSString *handle = req[@"handle"];
    if (![handle isKindOfClass:NSString.class] || handle.length < 3 || handle.length > 64) return @{@"ok": @NO, @"error": @"bad_handle"};
    id session = get(NSClassFromString(@"IMFMFSession"), @"sharedInstance");
    id fml = get(session, @"fmlSession");
    id fmHandle = get1(NSClassFromString(@"IMFindMyHandle"), @"handleWithIdentifier:", handle);
    id target = get(fmHandle, @"fmlHandle");
    if (!fml || !target) return @{@"ok": @YES, @"done": @NO, @"why": fml ? @"no_handle" : @"no_session"};
    if (![get1(session, @"findMyHandleIsSharingLocationWithMe:", fmHandle) boolValue])
        return @{@"ok": @YES, @"done": @NO, @"why": @"not_sharing"};
    long long priority = 1;
    BOOL stop = [req[@"stop"] boolValue];
    SEL s = NSSelectorFromString(stop ? @"stopRefreshingLocationForHandles:priority:isFromGroup:completion:"
                                      : @"startRefreshingLocationForHandles:priority:isFromGroup:completion:");
    if (![fml respondsToSelector:s]) return @{@"ok": @YES, @"done": @NO, @"why": @"no_api"};
    NSMethodSignature *sig = [fml methodSignatureForSelector:s];
    if (sig.numberOfArguments != 6 || sig.methodReturnType[0] != 'v' || [sig getArgumentTypeAtIndex:3][0] != 'q')
        return @{@"ok": @YES, @"done": @NO, @"why": @"no_api"};
    void (^done)(void) = ^{};
    ((void (*)(id, SEL, id, long long, BOOL, id))objc_msgSend)(fml, s, @[target], priority, NO, done);
    return @{@"ok": @YES, @"done": @YES};
}

static NSDictionary *askCardStatus(void) {
    NSMutableDictionary *o = [@{@"ok": @YES} mutableCopy];
    [o addEntriesFromDictionary:gAsk ?: @{@"state": @"none"}];
    return o;
}

static NSDictionary *handle(NSDictionary *req) {
    NSString *cmd = req[@"cmd"];
    if ([cmd isEqualToString:@"ping"]) return @{@"ok": @YES, @"version": kVersion, @"pid": @(getpid())};
    if ([cmd isEqualToString:@"tapback"]) return tapback(req);
    if ([cmd isEqualToString:@"linkCard"]) return linkCard(req);
    if ([cmd isEqualToString:@"shareName"]) return shareName(req);
    if ([cmd isEqualToString:@"typing"] || [cmd isEqualToString:@"read"]) {
        id chat = chatFor(req[@"handle"]);
        if (!chat) return @{@"ok": @YES, @"found": @NO};
        BOOL done = [cmd isEqualToString:@"typing"]
            ? callVoid(chat, @"setLocalUserIsTyping:", YES, [req[@"on"] boolValue])
            : callVoid(chat, @"markAllMessagesAsRead", NO, NO);
        return @{@"ok": @YES, @"found": @YES, @"done": @(done)};
    }
    if (!gLocation) return @{@"ok": @NO, @"error": @"location_off"};
    if ([cmd isEqualToString:@"location"]) return location(req[@"handle"]);
    if ([cmd isEqualToString:@"sharing"]) return sharingList();
    if ([cmd isEqualToString:@"refresh"]) return refresh(req[@"handle"]);
    if ([cmd isEqualToString:@"fmlRefresh"]) return fmlRefresh(req);
    if ([cmd isEqualToString:@"track"]) return track(req);
    if ([cmd isEqualToString:@"fmlLive"]) return fmlLiveCmd(req);
    if ([cmd isEqualToString:@"fmlLiveStatus"]) return fmlLiveStatus(req);
    if ([cmd isEqualToString:@"askCard"]) return askCardCmd(req);
    if ([cmd isEqualToString:@"askCardStatus"]) return askCardStatus();
    return @{@"ok": @NO, @"error": @"unknown_cmd"};
}

static void drain(void) {
    NSString *inDir = path(@"in");
    NSArray *names = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:inDir error:nil]
                      sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *name in names) {
        if (![name hasSuffix:@".json"]) continue;
        NSString *file = [inDir stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:file];
        unlink(file.fileSystemRepresentation);
        NSDictionary *req = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (nowMs() - name.longLongValue > 2000) continue;
        NSString *rid = [req isKindOfClass:NSDictionary.class] ? req[@"id"] : nil;
        if (![rid isKindOfClass:NSString.class] || rid.length > 64 || [rid containsString:@"/"]) continue;
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        @try { [out addEntriesFromDictionary:handle(req)]; }
        @catch (NSException *e) {
            out[@"ok"] = @NO; out[@"error"] = @"exception";
        }
        out[@"id"] = rid;
        writeJSON([path(@"out") stringByAppendingPathComponent:name], out);
    }
}

static BOOL isOurs(NSString *dir) {
    struct stat s;
    return lstat(dir.fileSystemRepresentation, &s) == 0 && S_ISDIR(s.st_mode) && s.st_uid == getuid();
}

static void start(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *sub in @[@"in", @"out"]) {
        [fm createDirectoryAtPath:path(sub) withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
    }
    for (NSString *p in @[kDir.stringByDeletingLastPathComponent, kDir, path(@"in"), path(@"out")]) {
        if (!isOurs(p)) { NSLog(@"zazu: request folder belongs to someone else"); return; }
        chmod(p.fileSystemRepresentation, 0700);
    }
    int fd = open(path(@"in").fileSystemRepresentation, O_EVTONLY);
    if (fd < 0) { NSLog(@"zazu: no request folder"); return; }
    gWatch = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd, DISPATCH_VNODE_WRITE, dispatch_get_main_queue());
    dispatch_source_set_event_handler(gWatch, ^{ drain(); });
    dispatch_source_set_cancel_handler(gWatch, ^{ close(fd); });
    dispatch_resume(gWatch);
    gBeat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gBeat, DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC, 200 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gBeat, ^{
        writeJSON(path(@"hb.json"), @{@"pid": @(getpid()), @"version": kVersion, @"location": @(gLocation), @"at": @(nowMs())});
    });
    dispatch_resume(gBeat);
    if (gLocation) {
        gShare = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(gShare, DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC, 200 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(gShare, ^{ watchSharing(); });
        dispatch_resume(gShare);
    }
    drain();
    NSLog(@"zazu %@ ready", kVersion);
}

static id gActivity;

__attribute__((constructor)) static void zazuHelperLoad(void) {
    unsetenv("DYLD_INSERT_LIBRARIES");
    const char *location = getenv("ZAZU_LOCATION");
    gLocation = location && strcmp(location, "1") == 0;
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.MobileSMS"]) return;
    gActivity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                                                              reason:@"Zazu helper heartbeat"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ start(); });
}
