#import <Foundation/Foundation.h>
// 防撤回（移植自 DouyinHelper 的实现思路：拦截 recalled 标记 + 提示 + 缓存）
// 开关 key: DYYYAntiRecallEnabled，默认关
@interface DYYYAntiRecall : NSObject
+ (void)install;
@end
