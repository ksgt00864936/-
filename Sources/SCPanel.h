#import "SCCommon.h"

/* 悬浮面板：气泡 + 展开面板，对应截图里的 相册/直连/内录/镜像/旋转/拉流 */
@interface SCPanel : NSObject

+ (instancetype)shared;
- (void)installIfNeeded;

/* 立刻刷新面板上的状态文字 */
- (void)refreshStatusNow;

@end

/* 调试用：把"当前执行到第几步"写到面板底部，闪退前最后一行就是线索 */
extern void SCStep(NSString *fmt, ...);

/* 启动后自动把协议弹窗滚到底并点掉「同意」 */
extern void SCAutoAgreeStart(void);