#import "DYYYAntiRecall.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "DYYYUtils.h"

static NSMutableDictionary *gOrig; // "Class|sel" -> NSValue(IMP)
static NSMutableSet *gRecalledTexts;
static NSMutableDictionary *gTextByID;
static NSMutableSet *gHooked; // 已 hook 的 Class|sel，防重扫重复包装
@interface DYYYAntiRecall ()
+ (void)scanAndHook;
@end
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
        gHooked = [NSMutableSet set];
        // 被撤回消息在文字右边显示「（已撤回）」
        Method lm = class_getInstanceMethod([UILabel class], @selector(setText:));
        IMP lorig = method_getImplementation(lm);
        static const void *kPrevText = &kPrevText;
        method_setImplementation(lm, imp_implementationWithBlock(^(UILabel *label, NSString *text) {
            if (DYYYAntiRecallEnabled()) {
                if (text.length && ![text hasSuffix:@"（已撤回）"]) {
                    BOOL hit = NO;
                    @synchronized (gRecalledTexts) { hit = [gRecalledTexts containsObject:text]; }
                    if (hit) text = [text stringByAppendingString:@"（已撤回）"];
                    else objc_setAssociatedObject(label, kPrevText, text, OBJC_ASSOCIATION_COPY_NONATOMIC);
                } else if (!text.length) {
                    // 撤回后内容被清成空：恢复该气泡上一次的原文
                    NSString *prev = objc_getAssociatedObject(label, kPrevText);
                    if (!prev.length) {
                        @synchronized (gRecalledTexts) { prev = [gRecalledTexts anyObject]; }
                    }
                    if (prev.length && ![prev hasSuffix:@"（已撤回）"])
                        text = [prev stringByAppendingString:@"（已撤回）"];
                }
            }
            ((void (*)(id, SEL, id))lorig)(label, @selector(setText:), text);
        }));
        // 表情/图片撤回后被清：恢复上一次图片
        Method im = class_getInstanceMethod([UIImageView class], @selector(setImage:));
        IMP iorig = method_getImplementation(im);
        static const void *kPrevImage = &kPrevImage;
        method_setImplementation(im, imp_implementationWithBlock(^(UIImageView *iv, UIImage *img) {
            if (DYYYAntiRecallEnabled()) {
                if (img) objc_setAssociatedObject(iv, kPrevImage, img, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                else {
                    UIImage *prev = objc_getAssociatedObject(iv, kPrevImage);
                    if (prev) img = prev;
                }
            }
            ((void (*)(id, SEL, id))iorig)(iv, @selector(setImage:), img);
        }));
    });
    [self scanAndHook];
}
// 抖音 IM 类可能是进聊天页才懒加载的，启动 1 秒扫一次会漏。
// scanAndHook 可重复调用：gHooked 去重，只补新出现的类。
+ (void)scanAndHook {
    if (!gHooked) return;
    @synchronized ([DYYYAntiRecall class]) {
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
                NSString *hk = [NSString stringWithFormat:@"%@|%@", name, s];
                if ([gHooked containsObject:hk]) continue;
                [gHooked addObject:hk];
                Method m = class_getInstanceMethod(cls, sel);
                gOrig[[NSString stringWithFormat:@"%@|%@", name, s]] =
                    [NSValue valueWithPointer:method_setImplementation(m, (IMP)DYYYSetRecalledHook)];
                hooked++;
            }
            for (NSString *s in getters) {
                SEL sel = NSSelectorFromString(s);
                if (!DYYYOwnMethod(cls, sel)) continue;
                NSString *hk = [NSString stringWithFormat:@"%@|%@", name, s];
                if ([gHooked containsObject:hk]) continue;
                Method m = class_getInstanceMethod(cls, sel);
                // 只拦 BOOL 返回的 getter
                char ret[8] = {0};
                method_getReturnType(m, ret, sizeof(ret));
                if (ret[0] != 'B' && ret[0] != 'c') continue;
                [gHooked addObject:hk];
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
                NSString *hk=[NSString stringWithFormat:@"%@|handleRecallMessageNotification:",NSStringFromClass(cl2[i])];
                if([gHooked containsObject:hk]) continue;
                [gHooked addObject:hk];
                Method m=class_getInstanceMethod(cl2[i],sel);
                IMP orig=method_getImplementation(m);
                method_setImplementation(m,imp_implementationWithBlock(^(id self,id note){
                    if(DYYYAntiRecallEnabled()) return;
                    ((void(*)(id,SEL,id))orig)(self,sel,note);
                }));
            }
            free(cl2);
        }

        // 模型层：消息内容被清成空时拦下，保留原文（cell 复用也不丢）
        {
            int c3=objc_getClassList(NULL,0);
            Class *cl3=(__unsafe_unretained Class*)malloc(sizeof(Class)*c3);
            objc_getClassList(cl3,c3);
            for(int i=0;i<c3;i++){
                NSString *name=NSStringFromClass(cl3[i]);
                if(![name containsString:@"Message"]) continue;
                if(![name hasPrefix:@"AWE"] && ![name hasPrefix:@"TIM"] &&
                   ![name hasPrefix:@"IES"]) continue;
                for(NSString *s in @[@"setText:",@"setContent:"]){
                    SEL sel=NSSelectorFromString(s);
                    if(!DYYYOwnMethod(cl3[i],sel)) continue;
                    Method m=class_getInstanceMethod(cl3[i],sel);
                    char at[16]={0}; method_getArgumentType(m,2,at,sizeof(at));
                    if(at[0]!='@') continue;
                    NSString *hk=[NSString stringWithFormat:@"%@|%@",name,s];
                    if([gHooked containsObject:hk]) continue;
                    [gHooked addObject:hk];
                    IMP orig=method_getImplementation(m);
                    method_setImplementation(m,imp_implementationWithBlock(^(id self,id v){
                        if(DYYYAntiRecallEnabled() &&
                           (!v || ([v isKindOfClass:NSString.class] && ![v length]))){
                            id cur=nil;
                            @try{cur=[self valueForKey:[s substringWithRange:NSMakeRange(3,s.length-4)].lowercaseString];}@catch(__unused NSException *e){}
                            if([cur isKindOfClass:NSString.class] && [cur length]){
                                @synchronized(gRecalledTexts){[gRecalledTexts addObject:cur];}
                                return;
                            }
                        }
                        ((void(*)(id,SEL,id))orig)(self,sel,v);
                    }));
                }
            }
            free(cl3);
        }

        // 按消息 ID 缓存原文：模型对象被换新、内容为空时恢复
        {
            if(!gTextByID) gTextByID=[NSMutableDictionary dictionary];
            int c4=objc_getClassList(NULL,0);
            Class *cl4=(__unsafe_unretained Class*)malloc(sizeof(Class)*c4);
            objc_getClassList(cl4,c4);
            for(int i=0;i<c4;i++){
                NSString *name=NSStringFromClass(cl4[i]);
                if(![name containsString:@"Message"]) continue;
                if(![name hasPrefix:@"AWE"] && ![name hasPrefix:@"TIM"] &&
                   ![name hasPrefix:@"IES"]) continue;
                for(NSString *s in @[@"text",@"content"]){
                    SEL sel=NSSelectorFromString(s);
                    if(!DYYYOwnMethod(cl4[i],sel)) continue;
                    Method m=class_getInstanceMethod(cl4[i],sel);
                    char rt[16]={0}; method_getReturnType(m,rt,sizeof(rt));
                    if(rt[0]!='@') continue;
                    NSString *hk=[NSString stringWithFormat:@"%@|get:%@",name,s];
                    if([gHooked containsObject:hk]) continue;
                    [gHooked addObject:hk];
                    IMP orig=method_getImplementation(m);
                    method_setImplementation(m,imp_implementationWithBlock(^id(id self){
                        id v=((id(*)(id,SEL))orig)(self,sel);
                        if(!DYYYAntiRecallEnabled()) return v;
                        NSString *mid=nil;
                        for(NSString *k in @[@"messageID",@"clientMessageID",@"awe_messageID",@"msgID",@"messageId"]){
                            @try{ id x=[self valueForKey:k];
                                if(x){mid=[x description];break;} }@catch(__unused NSException *e){}
                        }
                        if(!mid) return v;
                        if([v isKindOfClass:NSString.class] && [v length]){
                            @synchronized(gTextByID){ gTextByID[mid]=v; }
                            return v;
                        }
                        NSString *cached=nil;
                        @synchronized(gTextByID){ cached=gTextByID[mid]; }
                        if(cached) @synchronized(gRecalledTexts){ [gRecalledTexts addObject:cached]; }
                        return cached ?: v;
                    }));
                }
            }
            free(cl4);
        }
        if (hooked) NSLog(@"[DYYY] 防撤回扫描补 hook %d 处", hooked);
    }
}
@end
static void DYYYAntiRecallLoadImage(const struct mach_header *mh) {
    // 新镜像加载（懒加载的 IM 框架等）后补扫，合并短时间内的多次回调
    static volatile int pending = 0;
    if (!__sync_bool_compare_and_swap(&pending, 0, 1)) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        pending = 0;
        [DYYYAntiRecall scanAndHook];
    });
}
__attribute__((constructor)) static void DYYYAntiRecallInit(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [DYYYAntiRecall install]; });
    for (NSNumber *t in @[@4, @10, @25, @60]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [DYYYAntiRecall scanAndHook]; });
    }
    objc_addLoadImageFunc(DYYYAntiRecallLoadImage);
}
