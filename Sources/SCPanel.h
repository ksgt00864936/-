#import "SCCommon.h"

/* 悬浮面板：气泡 + 展开面板，对应截图里的 相册/直连/内录/镜像/旋转/拉流 */
@interface SCPanel : NSObject

+ (instancetype)shared;
- (void)installIfNeeded;

@end