#import "SCCommon.h"

@protocol SCFrameReader;

/* 相机 / 麦克风 / 预览 的运行时 hook（不依赖 Cydia Substrate，纯 objc runtime） */

@interface SCHookInstaller : NSObject

+ (instancetype)shared;
- (void)install;
- (BOOL)installed;

@end