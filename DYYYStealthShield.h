#import <Foundation/Foundation.h>
// 隐身护盾（移植自 HJJHelper 隐身护盾思路：网络层拦截上报）
// 开关: DYYYStealthProfileVisit / DYYYStealthViewHistory / DYYYStealthReadReceipt，默认关
@interface DYYYStealthShield : NSObject
+ (void)install;
+ (NSDictionary *)counters;
@end
