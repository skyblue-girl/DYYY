#import "DYYYAntiRecall.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "DYYYUtils.h"

static NSMutableDictionary *gOrigSetRecalled; // className -> NSValue(IMP)
static BOOL DYYYAntiRecallEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"DYYYAntiRecallEnabled"];
}
static void DYYYAntiRecallCache(id message) {
    @try {
        NSString *text = nil;
        for (NSString *key in @[@"text", @"content", @"messageText", @"displayText"]) {
            if ([message respondsToSelector:NSSelectorFromString(key)]) {
                id v = [message valueForKey:key];
                if ([v isKindOfClass:NSString.class] && [v length]) { text = v; break; }
            }
        }
        NSString *dir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *path = [dir stringByAppendingPathComponent:@"antirecall_cache.plist"];
        NSMutableArray *list = [NSMutableArray arrayWithContentsOfFile:path] ?: [NSMutableArray array];
        [list addObject:@{@"time": @([[NSDate date] timeIntervalSince1970]),
                          @"class": NSStringFromClass([message class]),
                          @"text": text ?: @""}];
        if (list.count > 500) [list removeObjectsInRange:NSMakeRange(0, list.count - 500)];
        [list writeToFile:path atomically:YES];
    } @catch (__unused NSException *e) {}
}
static void DYYYSetRecalledHook(id self, SEL _cmd, BOOL recalled) {
    if (recalled && DYYYAntiRecallEnabled()) {
        DYYYAntiRecallCache(self);
        dispatch_async(dispatch_get_main_queue(), ^{
            [DYYYUtils showToast:@"对方撤回了一条消息（已拦截）"];
        });
        return; // 不置位 recalled，原文保留显示
    }
    NSValue *v = gOrigSetRecalled[NSStringFromClass([self class])];
    if (v) ((void (*)(id, SEL, BOOL))[v pointerValue])(self, _cmd, recalled);
}
@implementation DYYYAntiRecall
+ (void)install {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gOrigSetRecalled = [NSMutableDictionary dictionary];
        int count = objc_getClassList(NULL, 0);
        Class *classes = (__unsafe_unretained Class *)malloc(sizeof(Class) * count);
        objc_getClassList(classes, count);
        SEL sel = @selector(setRecalled:);
        int hooked = 0;
        for (int i = 0; i < count; i++) {
            Class cls = classes[i];
            NSString *name = NSStringFromClass(cls);
            if (![name hasPrefix:@"AWE"]) continue;
            if (![name containsString:@"IM"] && ![name containsString:@"Message"]) continue;
            Method m = class_getInstanceMethod(cls, sel);
            if (!m) continue;
            // 只 hook 本类定义的方法，避免重复改父类
            unsigned int mc = 0;
            Method *methods = class_copyMethodList(cls, &mc);
            BOOL own = NO;
            for (unsigned int j = 0; j < mc; j++)
                if (method_getName(methods[j]) == sel) { own = YES; break; }
            free(methods);
            if (!own) continue;
            IMP orig = method_setImplementation(m, (IMP)DYYYSetRecalledHook);
            gOrigSetRecalled[name] = [NSValue valueWithPointer:orig];
            hooked++;
        }
        free(classes);
        NSLog(@"[DYYY] 防撤回已安装，hook %d 个消息类", hooked);
    });
}
@end
__attribute__((constructor)) static void DYYYAntiRecallInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ [DYYYAntiRecall install]; });
}
