#import "DYYYStealthShield.h"
#import <objc/runtime.h>

static NSMutableDictionary *gCounters;
static IMP gOrigResume;
static BOOL DYYYStealthOn(NSString *key) {
    // 缓存开关状态，避免高频拦截里反复读 defaults 烧 CPU
    static NSMutableDictionary *cache;
    static NSTimeInterval lastRefresh = 0;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    @synchronized ([DYYYStealthShield class]) {
        if (!cache || now - lastRefresh > 2) {
            cache = [NSMutableDictionary dictionary];
            lastRefresh = now;
        }
        NSNumber *v = cache[key];
        if (!v) {
            v = @([[NSUserDefaults standardUserDefaults] boolForKey:key]);
            cache[key] = v;
        }
        return v.boolValue;
    }
}
static void DYYYStealthCount(NSString *key) {
    @synchronized (gCounters) {
        gCounters[key] = @([gCounters[key] integerValue] + 1);
    }
}
// 返回命中的类别 key，未命中 nil。关键词为抖音上报接口常见片段（HJJ 原版地址加密，此为等效实现）
static NSString *DYYYStealthMatch(NSString *url) {
    NSString *u = url.lowercaseString;
    if (DYYYStealthOn(@"DYYYStealthProfileVisit") &&
        ([u containsString:@"visitor"] || [u containsString:@"profile_visit"] ||
         [u containsString:@"visit_record"] || [u containsString:@"homepage_visit"]))
        return @"profileVisit";
    if (DYYYStealthOn(@"DYYYStealthViewHistory") &&
        ([u containsString:@"view_history"] || [u containsString:@"watch_history"] ||
         [u containsString:@"history/report"] || [u containsString:@"footprint"] ||
         [u containsString:@"play_record"] || [u containsString:@"browse_record"]))
        return @"viewHistory";
    if (DYYYStealthOn(@"DYYYStealthReadReceipt") &&
        ([u containsString:@"read_receipt"] || [u containsString:@"mark_read"] ||
         [u containsString:@"im/read"] || [u containsString:@"message/read"] ||
         [u containsString:@"read_status"] || [u containsString:@"read_index"] ||
         [u containsString:@"readindex"] || [u containsString:@"im/ack"] ||
         [u containsString:@"message_ack"] || [u containsString:@"seen_status"]))
        return @"readReceipt";
    return nil;
}
static void DYYYTaskResumeHook(id self, SEL _cmd) {
    @try {
        NSURLRequest *req = [self respondsToSelector:@selector(originalRequest)] ? [self originalRequest] : nil;
        NSString *url = req.URL.absoluteString;
        if (url.length) {
            NSString *hit = DYYYStealthMatch(url);
            if (hit) {
                DYYYStealthCount(hit);
                return; // 不发出请求：不上报访客/足迹/已读
            }
        }
    } @catch (__unused NSException *e) {}
    ((void (*)(id, SEL))gOrigResume)(self, _cmd);
}

// 只拦参数全为对象、返回对象/void/BOOL 的方法，避免把整数参数当对象转发崩溃
static BOOL DYYYMethodTypesSafe(Method m) {
    char buf[256];
    method_getReturnType(m, buf, sizeof(buf));
    if (!(buf[0] == '@' || buf[0] == 'v' || buf[0] == 'B' || buf[0] == 'c')) return NO;
    unsigned int argc = method_getNumberOfArguments(m);
    for (unsigned int i = 2; i < argc; i++) {
        method_getArgumentType(m, i, buf, sizeof(buf));
        if (buf[0] != '@') return NO;
    }
    return YES;
}

// 按方法实际参数个数生成拦截 IMP，避免 trampoline 把垃圾寄存器当对象 retain 崩溃
static IMP DYYYMakeHookIMP(Method m, IMP orig, SEL selObj, NSString *switchKey, NSString *counterKey) {
    switch (method_getNumberOfArguments(m)) {
        case 2:
            return imp_implementationWithBlock(^id(id self) {
                if (DYYYStealthOn(switchKey)) { DYYYStealthCount(counterKey); return nil; }
                return ((id (*)(id, SEL))orig)(self, selObj);
            });
        case 3:
            return imp_implementationWithBlock(^id(id self, id a1) {
                if (DYYYStealthOn(switchKey)) { DYYYStealthCount(counterKey); return nil; }
                return ((id (*)(id, SEL, id))orig)(self, selObj, a1);
            });
        case 4:
            return imp_implementationWithBlock(^id(id self, id a1, id a2) {
                if (DYYYStealthOn(switchKey)) { DYYYStealthCount(counterKey); return nil; }
                return ((id (*)(id, SEL, id, id))orig)(self, selObj, a1, a2);
            });
        default:
            return imp_implementationWithBlock(^id(id self, id a1, id a2, id a3) {
                if (DYYYStealthOn(switchKey)) { DYYYStealthCount(counterKey); return nil; }
                return ((id (*)(id, SEL, id, id, id))orig)(self, selObj, a1, a2, a3);
            });
    }
}
@implementation DYYYStealthShield
+ (void)install {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gCounters = [NSMutableDictionary dictionary];
        // DY778 二进制证据：宿主 AWEProfileRecordHelper 负责主页访客记录上报，拦其上报类方法
        Class helper = NSClassFromString(@"AWEProfileRecordHelper");
        if (helper) {
            for (int pass = 0; pass < 2; pass++) {
                Class target = pass == 0 ? helper : object_getClass(helper);
                unsigned int mc = 0;
                Method *methods = class_copyMethodList(target, &mc);
                for (unsigned int i = 0; i < mc; i++) {
                    NSString *sel = NSStringFromSelector(method_getName(methods[i]));
                    NSString *low = sel.lowercaseString;
                    if ([low containsString:@"upload"] || [low containsString:@"report"] ||
                        [low containsString:@"recordvisit"] || [low containsString:@"visitrecord"] ||
                        [low containsString:@"postprofilerecord"] || [low containsString:@"profilerecord"]) {
                        IMP orig = method_getImplementation(methods[i]);
                        SEL selObj = method_getName(methods[i]);
                        unsigned int argc = method_getNumberOfArguments(methods[i]);
                        if (argc > 5) continue; // 参数过多的方法不拦，避免转发出错
                        if (!DYYYMethodTypesSafe(methods[i])) continue;
                        IMP hook = DYYYMakeHookIMP(methods[i], orig, selObj,
                                                   @"DYYYStealthProfileVisit", @"profileVisit");
                        method_setImplementation(methods[i], hook);
                    }
                }
                free(methods);
            }
        }
        // 群聊已读走 IM 长连接，网络层拦不到：扫描 IM 类的已读上报方法直接拦截
        {
            int count = objc_getClassList(NULL, 0);
            Class *classes = (__unsafe_unretained Class *)malloc(sizeof(Class) * count);
            objc_getClassList(classes, count);
            NSArray *needles = @[@"readreceipt", @"markread", @"sendread", @"reportread",
                                 @"readindex", @"updateread", @"syncRead".lowercaseString];
            int hooked = 0;
            for (int i = 0; i < count; i++) {
                Class cls2 = classes[i];
                NSString *name = NSStringFromClass(cls2);
                if (![name containsString:@"IM"] && ![name containsString:@"Message"] &&
                    ![name containsString:@"Chat"]) continue;
                for (int pass = 0; pass < 2; pass++) {
                    Class target = pass == 0 ? cls2 : object_getClass(cls2);
                    unsigned int mc = 0;
                    Method *methods = class_copyMethodList(target, &mc);
                    for (unsigned int j = 0; j < mc; j++) {
                        NSString *sel = NSStringFromSelector(method_getName(methods[j]));
                        NSString *low = sel.lowercaseString;
                        BOOL hit = NO;
                        for (NSString *n in needles) if ([low containsString:n]) { hit = YES; break; }
                        if (!hit) continue;
                        if (method_getNumberOfArguments(methods[j]) > 5) continue;
                        if (!DYYYMethodTypesSafe(methods[j])) continue;
                        IMP orig = method_getImplementation(methods[j]);
                        SEL selObj = method_getName(methods[j]);
                        method_setImplementation(methods[j],
                            DYYYMakeHookIMP(methods[j], orig, selObj,
                                            @"DYYYStealthReadReceipt", @"readReceipt"));
                        hooked++;
                    }
                    free(methods);
                }
            }
            free(classes);
            NSLog(@"[DYYY] 免已读 IM 方法拦截 %d 处", hooked);
        }
        // HJJ 证据：拦 NSURLSessionWebSocketTask 长连接，已读回执走这里
        Class wsCls = NSClassFromString(@"__NSCFURLSessionWebSocketTask") ?: [NSURLSessionWebSocketTask class];
        Method wm = class_getInstanceMethod(wsCls, @selector(sendMessage:completionHandler:));
        if (wm) {
            IMP worig = method_getImplementation(wm);
            method_setImplementation(wm, imp_implementationWithBlock(
                ^(id self, id message, void (^handler)(NSError *)) {
                    if (DYYYStealthOn(@"DYYYStealthReadReceipt") ||
                        DYYYStealthOn(@"DYYYStealthProfileVisit")) {
                        @try {
                            NSString *text = nil;
                            if ([message respondsToSelector:@selector(string)]) text = [message string];
                            if (!text && [message respondsToSelector:@selector(data)]) {
                                NSData *d = [message data];
                                if (d.length && d.length < 65536)
                                    text = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
                            }
                            NSString *low = text.lowercaseString;
                            if (low && ((DYYYStealthOn(@"DYYYStealthReadReceipt") &&
                                         ([low containsString:@"read"] || [low containsString:@"ack"] ||
                                          [low containsString:@"seen"])) ||
                                        (DYYYStealthOn(@"DYYYStealthProfileVisit") &&
                                         ([low containsString:@"visitor"] || [low containsString:@"profile"])))) {
                                DYYYStealthCount(@"readReceiptWS");
                                if (handler) handler(nil);
                                return;
                            }
                        } @catch (__unused NSException *e) {}
                    }
                    ((void (*)(id, SEL, id, id))worig)(self, @selector(sendMessage:completionHandler:), message, handler);
                }));
        }
        Class cls = NSClassFromString(@"__NSCFURLSessionTask") ?: [NSURLSessionTask class];
        Method m = class_getInstanceMethod(cls, @selector(resume));
        if (m) gOrigResume = method_setImplementation(m, (IMP)DYYYTaskResumeHook);
        NSLog(@"[DYYY] 隐身护盾已安装");
    });
}
+ (NSDictionary *)counters { return [gCounters copy] ?: @{}; }
@end
__attribute__((constructor)) static void DYYYStealthInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ [DYYYStealthShield install]; });
}
