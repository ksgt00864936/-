#import "SCCommon.h"

/* 卡密客户端：/api/v1/activate -> 拿 compact license（ES256）-> 本地验签 + 离线宽限 */

@interface SCLicense : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly, getter=isAuthorized) BOOL authorized;
@property (nonatomic, copy, readonly) NSString *statusText;

- (void)startWithCompletion:(void (^)(BOOL ok))completion;
- (void)activateWithCardKey:(NSString *)cardKey completion:(void (^)(BOOL ok, NSString *msg))completion;
- (void)refreshInBackground;

@end