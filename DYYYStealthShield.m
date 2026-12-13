#import "DYYYStealthShield.h"
#import <objc/runtime.h>

static NSMutableDictionary *gCounters;
static IMP gOrigResume;
static BOOL DYYYStealthOn(NSString *key) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:key];
}
static void DYYYStealthCount(NSString *key) {
    @synchronized (gCounters) {
        gCounters[key] = @([gCounters[key] integerValue] + 1);
    }
    NSLog(@"[DYYY] 隐身护盾拦截 %@ 累计 %@", key, gCounters[key]);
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
         [u containsString:@"read_status"]))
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
                        [low containsString:@"recordvisit"] || [low containsString:@"visitrecord"]) {
                        IMP orig = method_getImplementation(methods[i]);
                        NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(target), sel];
                        if (!gCounters[key]) {
                            gCounters[key] = [NSValue valueWithPointer:orig];
                            method_setImplementation(methods[i], imp_implementationWithBlock(^id(id self, ...) {
                                if (DYYYStealthOn(@"DYYYStealthProfileVisit")) {
                                    DYYYStealthCount(@"profileVisit");
                                    return nil;
                                }
                                return ((id (*)(id, SEL, ...))orig)(self, NSSelectorFromString(sel));
                            }));
                        }
                    }
                }
                free(methods);
            }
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
