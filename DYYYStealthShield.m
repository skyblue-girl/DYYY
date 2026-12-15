#import "DYYYStealthShield.h"
#import <objc/runtime.h>

static NSMutableDictionary *gCounters;
static NSMutableSet *gStealthHooked; // 已 hook 的 Class|sel，防重扫重复包装
@interface DYYYStealthShield ()
+ (void)scanAndHook;
@end
static IMP gOrigResume;
static CFMutableSetRef gStealthSeenClasses; // perf: 已扫描过的 Class 指针，重扫只处理新增类
static volatile BOOL gStealthInstalled = NO;
static dispatch_queue_t DYYYStealthQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      q = dispatch_queue_create("com.dyyy.stealth.scan", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return q;
}
static BOOL DYYYStealthAnyEnabled(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    return [d boolForKey:@"DYYYStealthProfileVisit"] || [d boolForKey:@"DYYYStealthViewHistory"] ||
           [d boolForKey:@"DYYYStealthReadReceipt"];
}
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
        gStealthHooked = [NSMutableSet set];
    });
    /* scan disabled: exact hooks only */
}
// 确切宿主类可能是懒加载的，启动 1 秒扫一次会漏；可重复调用，gStealthHooked 去重
+ (void)scanAndHook {
    if (!gStealthHooked) return;
    static int lastCount = 0;
    int nowCount = objc_getClassList(NULL, 0);
    if (nowCount == lastCount) return;
    lastCount = nowCount;
    @synchronized ([DYYYStealthShield class]) {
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
                    if ([low hasPrefix:@"postprofilerecord"]) {
                        IMP orig = method_getImplementation(methods[i]);
                        SEL selObj = method_getName(methods[i]);
                        unsigned int argc = method_getNumberOfArguments(methods[i]);
                        if (argc > 5) continue; // 参数过多的方法不拦，避免转发出错
                        if (!DYYYMethodTypesSafe(methods[i])) continue;
                        NSString *hk = [NSString stringWithFormat:@"%d|%@", pass, sel];
                        if ([gStealthHooked containsObject:hk]) continue;
                        [gStealthHooked addObject:hk];
                        IMP hook = DYYYMakeHookIMP(methods[i], orig, selObj,
                                                   @"DYYYStealthProfileVisit", @"profileVisit");
                        method_setImplementation(methods[i], hook);
                    }
                }
                free(methods);
            }
        }


        // perf: 原来这里对「全部类」做 3 次 objc_getClassList + class_copyMethodList（会 realize 全部类），
        // 现在合并成一遍，并且只处理上次扫描之后新出现的类。
        // DYins 证据：reportUserDetailVisitIfNeeded: 主页访问上报确切方法；recordHistory:note: 浏览记录确切方法
        // Yuki 证据：markConversationAsRead:...sendToServer: 免已读时把 sendToServer 改 NO
        {
            SEL selVisit = @selector(reportUserDetailVisitIfNeeded:);
            SEL selHist = @selector(recordHistory:note:);
            SEL selMark = @selector(markConversationAsRead:tillPullIndex:tillBadgeCount:tillMuteReadBadgeCountInfos:sendToServer:completion:);
            SEL selAll = @selector(markAllConversationsAsReadWithSendToServerFlag:);
            SEL selStranger = @selector(markStrangerBoxConversationsAsReadWithSendToServerFlag:);
            if (!gStealthSeenClasses) gStealthSeenClasses = CFSetCreateMutable(NULL, 0, NULL);
            int total = objc_getClassList(NULL, 0);
            Class *classes = (__unsafe_unretained Class *)malloc(sizeof(Class) * total);
            total = objc_getClassList(classes, total);
            for (int i = 0; i < total; i++) {
                const void *seenKey = (__bridge const void *)classes[i];
                if (CFSetContainsValue(gStealthSeenClasses, seenKey)) continue;
                CFSetAddValue(gStealthSeenClasses, seenKey);
                // 只查本类方法表，不调 class_getInstanceMethod，避免触发 WebView 等类的 +initialize 导致闪退
                unsigned int mc = 0;
                Method *list = class_copyMethodList(classes[i], &mc);
                for (unsigned int j = 0; j < mc; j++) {
                    SEL sel = method_getName(list[j]);
                    if (sel == selVisit) {
                        NSString *hk = [NSString stringWithFormat:@"%@|reportUserDetailVisitIfNeeded:", NSStringFromClass(classes[i])];
                        if ([gStealthHooked containsObject:hk]) continue;
                        [gStealthHooked addObject:hk];
                        IMP orig = method_getImplementation(list[j]);
                        method_setImplementation(list[j], imp_implementationWithBlock(
                            ^(id self, id arg) {
                                if (DYYYStealthOn(@"DYYYStealthProfileVisit")) {
                                    DYYYStealthCount(@"profileVisit");
                                    return;
                                }
                                ((void (*)(id, SEL, id))orig)(self, selVisit, arg);
                            }));
                    } else if (sel == selHist) {
                        NSString *hk = [NSString stringWithFormat:@"%@|recordHistory:note:", NSStringFromClass(classes[i])];
                        if ([gStealthHooked containsObject:hk]) continue;
                        [gStealthHooked addObject:hk];
                        IMP orig = method_getImplementation(list[j]);
                        method_setImplementation(list[j], imp_implementationWithBlock(
                            ^(id self, id a1, id a2) {
                                if (DYYYStealthOn(@"DYYYStealthViewHistory")) {
                                    DYYYStealthCount(@"browseHistory");
                                    return;
                                }
                                ((void (*)(id, SEL, id, id))orig)(self, selHist, a1, a2);
                            }));
                    } else if (sel == selMark) {
                        NSString *hk = [NSString stringWithFormat:@"%@|markConversationAsRead", NSStringFromClass(classes[i])];
                        if ([gStealthHooked containsObject:hk]) continue;
                        [gStealthHooked addObject:hk];
                        IMP orig = method_getImplementation(list[j]);
                        method_setImplementation(list[j], imp_implementationWithBlock(
                            ^(id self, id conv, long long idx, long long badge, id infos, BOOL send, id completion) {
                                if (DYYYStealthOn(@"DYYYStealthReadReceipt")) send = NO;
                                ((void (*)(id, SEL, id, long long, long long, id, BOOL, id))orig)(
                                    self, selMark, conv, idx, badge, infos, send, completion);
                            }));
                    } else if (sel == selAll || sel == selStranger) {
                        NSString *hk = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(classes[i]), NSStringFromSelector(sel)];
                        if ([gStealthHooked containsObject:hk]) continue;
                        [gStealthHooked addObject:hk];
                        IMP orig = method_getImplementation(list[j]);
                        SEL hookedSel = sel;
                        method_setImplementation(list[j], imp_implementationWithBlock(
                            ^(id self, BOOL flag) {
                                if (DYYYStealthOn(@"DYYYStealthReadReceipt")) flag = NO;
                                ((void (*)(id, SEL, BOOL))orig)(self, hookedSel, flag);
                            }));
                    }
                }
                free(list);
            }
            free(classes);
        }
    }
    static dispatch_once_t wsOnce;
    dispatch_once(&wsOnce, ^{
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
// perf: 三个隐身开关都关时（默认）不扫描、不 hook（原来无论开关都在主线程全量扫类 + hook 所有 NSURLSessionTask.resume）。
// 开关打开后（启动时或运行中）在后台低优先级队列里安装。
static void DYYYStealthRequestInstall(void) {
    if (gStealthInstalled || !DYYYStealthAnyEnabled()) return;
    static volatile int pendingInstall = 0;
    if (!__sync_bool_compare_and_swap(&pendingInstall, 0, 1)) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), DYYYStealthQueue(), ^{
        pendingInstall = 0;
        if (gStealthInstalled || !DYYYStealthAnyEnabled()) return;
        gStealthInstalled = YES;
        [DYYYStealthShield install];
        [DYYYStealthShield scanAndHook];
    });
}
static void DYYYStealthLoadImage(const struct mach_header *mh) {
    if (!gStealthInstalled) return;
    static volatile int pending = 0;
    if (!__sync_bool_compare_and_swap(&pending, 0, 1)) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   DYYYStealthQueue(), ^{
        pending = 0;
        [DYYYStealthShield scanAndHook];
    });
}
__attribute__((constructor)) static void DYYYStealthInit(void) {
    DYYYStealthRequestInstall();
    [[NSNotificationCenter defaultCenter] addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:nil
                                                  usingBlock:^(NSNotification *n) { DYYYStealthRequestInstall(); }];
    objc_addLoadImageFunc(DYYYStealthLoadImage);
}
