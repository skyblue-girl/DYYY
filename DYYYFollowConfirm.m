#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "DYYYBottomAlertView.h"

// 关注二次确认（唯一实现层）
// 注意：DYYY.xm 里 AWEPlayInteractionUserAvatarElement /
// AWEPlayInteractionUserAvatarFollowController 的 onFollowViewClicked:
// 旧 Logos 确认弹窗已改为直接 %orig，避免与本文件叠成多层弹窗：
// 一次点击会链式命中 PromptController -> Element -> FollowController，
// 多层弹窗确认后原方法被执行多次（关注后又被重复触发），
// 关注气泡不消失、原位置还能点，就是这么来的。
__attribute__((used)) static const char *kMarker = "dyyy_follow_confirm_v6_avatar_passthrough";

static NSMutableSet *gHooked;
static BOOL gConfirmShowing;        // 确认弹窗已弹出，同一点击的重复命中直接吞掉
static NSInteger gExecutingConfirmed; // 正在执行已确认的原方法，嵌套链式命中直接放行
static BOOL gSelfHiding;            // 正在由我们隐藏气泡，区分宿主的 setHidden:

static char kDoneKey;   // 气泡已确认关注的时间戳（NSNumber）
static char kAuthorKey; // 气泡已确认关注的作者 ID（NSString，可空）

static BOOL Enabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"DYYYFollowTips"];
}
static BOOL Own(Class c, SEL s) {
    unsigned n = 0;
    Method *ms = class_copyMethodList(c, &n);
    for (unsigned i = 0; i < n; i++)
        if (method_getName(ms[i]) == s) { free(ms); return YES; }
    free(ms);
    return NO;
}
static id SafeVal(id o, NSString *k) {
    if (!o) return nil;
    @try {
        if ([o respondsToSelector:NSSelectorFromString(k)]) return [o valueForKey:k];
    } @catch (__unused NSException *e) {}
    return nil;
}

#pragma mark - 关注状态 / 作者

static BOOL FollowedValue(id v) {
    if (!v) return NO;
    if ([v isKindOfClass:NSNumber.class]) return [v integerValue] != 0;
    if ([v isKindOfClass:NSString.class]) return [v boolValue] || [v integerValue] != 0;
    return NO;
}
static BOOL AlreadyFollowed(id root, int depth, NSMutableSet *seen) {
    if (!root || depth < 0) return NO;
    NSValue *ptr = [NSValue valueWithPointer:(__bridge void *)root];
    if ([seen containsObject:ptr]) return NO;
    [seen addObject:ptr];
    for (NSString *k in @[@"isFollowed", @"isFollowing", @"followed", @"isFollow",
                          @"followStatus", @"relation", @"followRelation"]) {
        if (FollowedValue(SafeVal(root, k))) return YES;
    }
    if (depth == 0) return NO;
    for (NSString *k in @[@"model", @"author", @"user", @"userModel", @"awemeModel",
                          @"viewModel", @"data", @"targetUser", @"followUser"]) {
        if (AlreadyFollowed(SafeVal(root, k), depth - 1, seen)) return YES;
    }
    id view = SafeVal(root, @"view");
    if (view && [view isKindOfClass:UIView.class] &&
        [NSStringFromClass([view class]) containsString:@"Follow"] &&
        (((UIView *)view).hidden || ((UIView *)view).alpha < 0.01)) return YES;
    return NO;
}
static id AuthorObject(id root, int depth, NSMutableSet *seen) {
    if (!root || depth < 0) return nil;
    NSValue *ptr = [NSValue valueWithPointer:(__bridge void *)root];
    if ([seen containsObject:ptr]) return nil;
    [seen addObject:ptr];
    if (SafeVal(root, @"nickname") || SafeVal(root, @"uid") || SafeVal(root, @"secUID"))
        return root;
    if (depth == 0) return nil;
    for (NSString *k in @[@"author", @"user", @"targetUser", @"followUser",
                          @"model", @"awemeModel", @"userModel", @"viewModel", @"data"]) {
        id a = AuthorObject(SafeVal(root, k), depth - 1, seen);
        if (a) return a;
    }
    return nil;
}
static NSString *AuthorID(id self, id arg) {
    for (id root in @[self ?: [NSNull null], arg ?: [NSNull null]]) {
        if ([root isKindOfClass:NSNull.class]) continue;
        id author = AuthorObject(root, 3, [NSMutableSet set]);
        if (!author) continue;
        for (NSString *k in @[@"uid", @"userID", @"userId", @"secUID", @"secUid",
                              @"idString", @"authorID"]) {
            id v = SafeVal(author, k);
            if ([v isKindOfClass:NSString.class] && [(NSString *)v length]) return v;
            if ([v isKindOfClass:NSNumber.class] && [v longLongValue]) return [v stringValue];
        }
    }
    return nil;
}

#pragma mark - 关注气泡定位 / 隐藏

static UIView *PromptViewIn(UIView *v, int depth) {
    if (!v || depth < 0) return nil;
    if ([NSStringFromClass([v class]) isEqualToString:@"AWEPlayInteractionFollowPromptView"])
        return v;
    for (UIView *sub in v.subviews) {
        UIView *hit = PromptViewIn(sub, depth - 1);
        if (hit) return hit;
    }
    return nil;
}
static UIView *PromptViewOf(id self, id arg) {
    // 手势的 view 就是关注气泡本身（诊断确认：FollowPromptView 上挂 tap 手势）
    id gv = SafeVal(arg, @"view");
    if ([gv isKindOfClass:UIView.class]) {
        UIView *hit = PromptViewIn((UIView *)gv, 2);
        if (hit) return hit;
        for (UIView *p = ((UIView *)gv).superview; p; p = p.superview) {
            hit = PromptViewIn(p, 2);
            if (hit) return hit;
        }
    }
    if ([self isKindOfClass:UIView.class]) {
        UIView *hit = PromptViewIn((UIView *)self, 3);
        if (hit) return hit;
    }
    for (NSString *k in @[@"followPromptView", @"promptView", @"followView", @"view"]) {
        id v = SafeVal(self, k);
        if ([v isKindOfClass:UIView.class]) {
            UIView *hit = PromptViewIn((UIView *)v, 3);
            if (hit) return hit;
        }
    }
    return nil;
}
static void HidePrompt(UIView *view, NSString *authorID) {
    if (!view) return;
    objc_setAssociatedObject(view, &kDoneKey,
                             @([[NSDate date] timeIntervalSince1970]),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (authorID.length)
        objc_setAssociatedObject(view, &kAuthorKey, authorID,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
    view.userInteractionEnabled = YES; // 只隐藏气泡，不禁用点击：头像区域仍可点（跳主页）
    gSelfHiding = YES;
    view.hidden = YES;
    gSelfHiding = NO;
    // 宿主关注成功回调是异步的，可能又把气泡刷出来；短时间内补隐藏两次。
    // 超过 2 秒后宿主再 setHidden:NO 视为新作者/关注失败，交还宿主（见 setHidden: hook）。
    __weak UIView *weakView = view;
    for (NSNumber *t in @[@0.35, @1.2]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(t.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIView *v = weakView;
            if (!v || !objc_getAssociatedObject(v, &kDoneKey)) return;
            v.userInteractionEnabled = YES;
            if (!v.hidden) {
                gSelfHiding = YES;
                v.hidden = YES;
                gSelfHiding = NO;
            }
        });
    }
}
static void ClearDone(UIView *view) {
    objc_setAssociatedObject(view, &kDoneKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(view, &kAuthorKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    view.userInteractionEnabled = YES;
}

#pragma mark - 点击处理（单层弹窗）

static void HandleTap(id self, id arg, void (^origBlock)(void)) {
    // 已确认后执行原方法时，链式命中的下层 hook 直接放行，不再弹窗、不重复执行确认
    if (gExecutingConfirmed > 0) { origBlock(); return; }
    if (!Enabled()) { origBlock(); return; }

    UIView *prompt = PromptViewOf(self, arg);
    if (prompt && objc_getAssociatedObject(prompt, &kDoneKey)) {
        // 这个气泡已经确认关注过：原位置不消失/还能点的问题在这里兜底，
        // 保持隐藏、不弹窗，点击放行宿主（点头像跳主页）
        NSString *doneAuthor = objc_getAssociatedObject(prompt, &kAuthorKey);
        NSString *curAuthor = AuthorID(self, arg);
        if (!doneAuthor.length || !curAuthor.length ||
            [doneAuthor isEqualToString:curAuthor]) {
            // 已关注：只保持气泡隐藏，点击放行给宿主。
            // 头像点击与关注气泡共用这条链，吞掉 orig 会让点头像跳主页也没反应。
            HidePrompt(prompt, doneAuthor);
            gExecutingConfirmed++;
            @try { origBlock(); } @finally { gExecutingConfirmed--; }
            return;
        }
        ClearDone(prompt); // cell 复用到别的作者，恢复正常
    }
    // 同一次点击链式命中多个 hook 方法时，只弹一个窗，其余吞掉
    if (gConfirmShowing) return;

    NSMutableSet *seen = [NSMutableSet set];
    if (AlreadyFollowed(self, 3, seen) ||
        (arg && AlreadyFollowed(arg, 2, seen))) {
        origBlock(); // 已关注点头像等：不弹窗
        return;
    }

    NSString *authorID = AuthorID(self, arg);
    NSString *title = @"关注确认";
    NSString *message = @"";
    NSString *avatarURL = @"";
    id author = AuthorObject(self, 3, [NSMutableSet set]) ?:
                AuthorObject(arg, 2, [NSMutableSet set]);
    if (author) {
        id nick = SafeVal(author, @"nickname");
        if ([nick isKindOfClass:NSString.class] && [(NSString *)nick length]) title = nick;
        id sig = SafeVal(author, @"signature");
        if ([sig isKindOfClass:NSString.class]) message = sig;
        id thumb = SafeVal(author, @"avatarThumb");
        id list = SafeVal(thumb, @"originURLList");
        if ([list isKindOfClass:NSArray.class] && [(NSArray *)list count] &&
            [[(NSArray *)list firstObject] isKindOfClass:NSString.class])
            avatarURL = [(NSArray *)list firstObject];
    }

    gConfirmShowing = YES;
    void (^show)(void) = ^{
        UIViewController *vc = [DYYYBottomAlertView
            showAlertWithTitle:title message:message avatarURL:avatarURL
            cancelButtonText:@"取消" confirmButtonText:@"关注"
            cancelAction:^{ gConfirmShowing = NO; }
            closeAction:^{ gConfirmShowing = NO; }
            confirmAction:^{
                gConfirmShowing = NO;
                gExecutingConfirmed++;
                @try { origBlock(); } @finally { gExecutingConfirmed--; }
                // 确认后立刻只隐藏关注气泡（不禁用头像点击），不等宿主异步刷新；
                // 原方法执行后气泡可能才定位到，再找一次
                HidePrompt(prompt ?: PromptViewOf(self, arg), authorID);
            }];
        if (!vc) gConfirmShowing = NO; // 弹窗没呈现出来，别把后续点击全吞掉
    };
    if ([NSThread isMainThread]) show();
    else dispatch_async(dispatch_get_main_queue(), show);
}

#pragma mark - Hook 安装

static void HookPromptViewVisibility(void) {
    Class cls = NSClassFromString(@"AWEPlayInteractionFollowPromptView");
    if (!cls) return;
    // setHidden: 宿主在关注成功/ cell 复用时靠它控制气泡显隐。
    // orig 是 DYYY.xm 的 Logos 实现（移除头像加号开关），链式调用保留。
    SEL sel = @selector(setHidden:);
    NSString *hk = @"AWEPlayInteractionFollowPromptView|setHidden:";
    if (Own(cls, sel) && ![gHooked containsObject:hk]) {
        [gHooked addObject:hk];
        Method m = class_getInstanceMethod(cls, sel);
        IMP orig = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(UIView *self, BOOL hidden) {
            NSNumber *done = objc_getAssociatedObject(self, &kDoneKey);
            if (done && !hidden && !gSelfHiding) {
                NSTimeInterval elapsed =
                    [[NSDate date] timeIntervalSince1970] - done.doubleValue;
                if (elapsed < 2.0) {
                    // 刚确认关注，宿主异步刷新想把气泡刷回来：压住，保持消失
                    self.userInteractionEnabled = YES;
                    ((void (*)(id, SEL, BOOL))orig)(self, sel, YES);
                    return;
                }
                // 超过 2 秒宿主主动显示：新作者（cell 复用）或关注失败，交还宿主
                ClearDone(self);
            }
            ((void (*)(id, SEL, BOOL))orig)(self, sel, hidden);
        }));
    }
    // layoutSubviews: 已确认的气泡在布局时也保持隐藏（不禁用点击）
    SEL lsel = @selector(layoutSubviews);
    NSString *lhk = @"AWEPlayInteractionFollowPromptView|layoutSubviews";
    if (Own(cls, lsel) && ![gHooked containsObject:lhk]) {
        [gHooked addObject:lhk];
        Method m = class_getInstanceMethod(cls, lsel);
        IMP orig = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(UIView *self) {
            ((void (*)(id, SEL))orig)(self, lsel);
            if (objc_getAssociatedObject(self, &kDoneKey)) {
                self.userInteractionEnabled = YES;
                if (!self.hidden) {
                    gSelfHiding = YES;
                    self.hidden = YES;
                    gSelfHiding = NO;
                }
            }
        }));
    }
}

static void HookExact(void) {
    if (!gHooked) gHooked = [NSMutableSet set];
    HookPromptViewVisibility();
    NSArray *classes = @[@"AWEPlayInteractionUserAvatarFollowPromptController",
        @"AWEPlayInteractionUserAvatarElement",
        @"AWEPlayInteractionUserAvatarFollowController",
        @"AWEPlayInteractionUserProfileContainerView",
        @"AWEPlayInteractionFollowPromptView",
        @"AWEPlayInteractionViewController", @"AWEFeedCellViewController"];
    for (NSString *cn in classes) {
        Class cls = NSClassFromString(cn);
        if (!cls) continue;
        for (NSString *sn in @[@"onFollowViewClicked:", @"handleFollowTap",
                               @"followPromptViewClicked:", @"clickFollowButton",
                               @"actionFollow:"]) {
            SEL sel = NSSelectorFromString(sn);
            if (!Own(cls, sel)) continue;
            NSString *hk = [NSString stringWithFormat:@"%@|%@", cn, sn];
            if ([gHooked containsObject:hk]) continue;
            [gHooked addObject:hk];
            Method m = class_getInstanceMethod(cls, sel);
            IMP orig = method_getImplementation(m);
            if ([sn hasSuffix:@":"]) {
                method_setImplementation(m, imp_implementationWithBlock(^(id self, id arg) {
                    HandleTap(self, arg, ^{
                        ((void (*)(id, SEL, id))orig)(self, sel, arg);
                    });
                }));
            } else {
                method_setImplementation(m, imp_implementationWithBlock(^(id self) {
                    HandleTap(self, nil, ^{
                        ((void (*)(id, SEL))orig)(self, sel);
                    });
                }));
            }
        }
        for (NSString *sn in @[@"interactor_onFollowViewClicked:allowDialog:comletion:",
                               @"interactor_onFollowViewClicked:comletion:"]) {
            SEL sel = NSSelectorFromString(sn);
            if (!Own(cls, sel)) continue;
            NSString *hk = [NSString stringWithFormat:@"%@|%@", cn, sn];
            if ([gHooked containsObject:hk]) continue;
            [gHooked addObject:hk];
            Method m = class_getInstanceMethod(cls, sel);
            IMP orig = method_getImplementation(m);
            if ([sn containsString:@"allowDialog"]) {
                method_setImplementation(m, imp_implementationWithBlock(
                    ^(id self, id a, BOOL b, id c) {
                        HandleTap(self, a, ^{
                            ((void (*)(id, SEL, id, BOOL, id))orig)(self, sel, a, b, c);
                        });
                    }));
            } else {
                method_setImplementation(m, imp_implementationWithBlock(
                    ^(id self, id a, id c) {
                        HandleTap(self, a, ^{
                            ((void (*)(id, SEL, id, id))orig)(self, sel, a, c);
                        });
                    }));
            }
        }
    }
}

__attribute__((constructor)) static void DYYYFollowConfirmInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ HookExact(); });
    for (NSNumber *t in @[@1, @3, @8]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(t.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ HookExact(); });
    }
}
