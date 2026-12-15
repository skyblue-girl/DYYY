#import "DYYYAntiRecall.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "DYYYUtils.h"

static NSMutableDictionary *gOrig; // "Class|sel" -> NSValue(IMP)
static NSMutableSet *gRecalledTexts;
static BOOL DYYYAntiRecallEnabled(void) {
    static BOOL cached = NO;
    static NSTimeInterval lastRefresh = 0;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - lastRefresh > 2) {
        lastRefresh = now;
        cached = [[NSUserDefaults standardUserDefaults] boolForKey:@"DYYYAntiRecallEnabled"];
    }
    return cached;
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
static IMP DYYYOrigFor(id self, SEL sel) {
    // 沿类链找原 IMP
    Class cls = [self class];
    while (cls) {
        NSValue *v = gOrig[[NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), NSStringFromSelector(sel)]];
        if (v) return [v pointerValue];
        cls = class_getSuperclass(cls);
    }
    return NULL;
}
// 写入端：setRecalled: / setIsRecalled:
static void DYYYSetRecalledHook(id self, SEL _cmd, BOOL recalled) {
    if (recalled && DYYYAntiRecallEnabled()) {
        DYYYAntiRecallCache(self);
        @try {
            for (NSString *key in @[@"text", @"content", @"messageText", @"displayText"]) {
                if ([self respondsToSelector:NSSelectorFromString(key)]) {
                    id v = [self valueForKey:key];
                    if ([v isKindOfClass:NSString.class] && [v length]) {
                        @synchronized (gRecalledTexts) { [gRecalledTexts addObject:v]; }
                        break;
                    }
                }
            }
        } @catch (__unused NSException *e) {}
        return;
    }
    IMP orig = DYYYOrigFor(self, _cmd);
    if (orig) ((void (*)(id, SEL, BOOL))orig)(self, _cmd, recalled);
}
// 读取端：recalled / isRecalled 永远报未撤回，界面不会换成撤回提示
static BOOL DYYYGetRecalledHook(id self, SEL _cmd) {
    if (DYYYAntiRecallEnabled()) return NO;
    IMP orig = DYYYOrigFor(self, _cmd);
    return orig ? ((BOOL (*)(id, SEL))orig)(self, _cmd) : NO;
}
static BOOL DYYYOwnMethod(Class cls, SEL sel) {
    unsigned int mc = 0;
    Method *methods = class_copyMethodList(cls, &mc);
    BOOL own = NO;
    for (unsigned int i = 0; i < mc; i++)
        if (method_getName(methods[i]) == sel) { own = YES; break; }
    free(methods);
    return own;
}
@implementation DYYYAntiRecall
+ (void)install {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gOrig = [NSMutableDictionary dictionary];
        gRecalledTexts = [NSMutableSet set];
        // 被撤回消息在文字右边显示「（已撤回）」
        Method lm = class_getInstanceMethod([UILabel class], @selector(setText:));
        IMP lorig = method_getImplementation(lm);
        method_setImplementation(lm, imp_implementationWithBlock(^(UILabel *label, NSString *text) {
            if (text.length && gRecalledTexts.count && DYYYAntiRecallEnabled() &&
                ![text hasSuffix:@"（已撤回）"]) {
                BOOL hit = NO;
                @synchronized (gRecalledTexts) { hit = [gRecalledTexts containsObject:text]; }
                if (hit) text = [text stringByAppendingString:@"（已撤回）"];
            }
            ((void (*)(id, SEL, id))lorig)(label, @selector(setText:), text);
        }));
        int count = objc_getClassList(NULL, 0);
        Class *classes = (__unsafe_unretained Class *)malloc(sizeof(Class) * count);
        objc_getClassList(classes, count);
        NSArray *setters = @[@"setRecalled:", @"setIsRecalled:"];
        NSArray *getters = @[@"recalled", @"isRecalled"];
        int hooked = 0;
        for (int i = 0; i < count; i++) {
            Class cls = classes[i];
            NSString *name = NSStringFromClass(cls);
            if (![name hasPrefix:@"AWE"] && ![name containsString:@"IM"] &&
                ![name containsString:@"Message"] && ![name containsString:@"Chat"]) continue;
            for (NSString *s in setters) {
                SEL sel = NSSelectorFromString(s);
                if (!DYYYOwnMethod(cls, sel)) continue;
                Method m = class_getInstanceMethod(cls, sel);
                gOrig[[NSString stringWithFormat:@"%@|%@", name, s]] =
                    [NSValue valueWithPointer:method_setImplementation(m, (IMP)DYYYSetRecalledHook)];
                hooked++;
            }
            for (NSString *s in getters) {
                SEL sel = NSSelectorFromString(s);
                if (!DYYYOwnMethod(cls, sel)) continue;
                Method m = class_getInstanceMethod(cls, sel);
                // 只拦 BOOL 返回的 getter
                char ret[8] = {0};
                method_getReturnType(m, ret, sizeof(ret));
                if (ret[0] != 'B' && ret[0] != 'c') continue;
                gOrig[[NSString stringWithFormat:@"%@|%@", name, s]] =
                    [NSValue valueWithPointer:method_setImplementation(m, (IMP)DYYYGetRecalledHook)];
                hooked++;
            }
        }
        free(classes);

        // Yuki/DouyinHelper 同款：拦撤回通知处理，群聊撤回走通知刷新界面
        {
            SEL sel=@selector(handleRecallMessageNotification:);
            int c2=objc_getClassList(NULL,0);
            Class *cl2=(__unsafe_unretained Class*)malloc(sizeof(Class)*c2);
            objc_getClassList(cl2,c2);
            for(int i=0;i<c2;i++){
                if(!DYYYOwnMethod(cl2[i],sel)) continue;
                Method m=class_getInstanceMethod(cl2[i],sel);
                IMP orig=method_getImplementation(m);
                method_setImplementation(m,imp_implementationWithBlock(^(id self,id note){
                    if(DYYYAntiRecallEnabled()) return;
                    ((void(*)(id,SEL,id))orig)(self,sel,note);
                }));
            }
            free(cl2);
        }
        NSLog(@"[DYYY] 防撤回已安装，hook %d 处", hooked);
    });
}
@end
__attribute__((constructor)) static void DYYYAntiRecallInit(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [DYYYAntiRecall install]; });
}
