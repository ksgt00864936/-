#import "SCCommon.h"
#import "SCHookInstaller.h"
#import "SCConfig.h"
#import "SCPipeline.h"
#import "SCPanel.h"
#import "SCLicense.h"
#import "SCFrameStore.h"
#import "SCAudioStore.h"

/* ==================== 入口 ====================
 * 用 __attribute__((constructor)) 而非 Cydia Substrate %ctor，
 * 这样"全能签"等自签工具签名后无需依赖 MobileSubstrate 也能加载。
 */

__attribute__((constructor))
static void SCEntry(void) {
    @autoreleasepool {
        if (![NSThread isMainThread]) {
            dispatch_async(dispatch_get_main_queue(), ^{ SCEntry(); });
            return;
        }

        SC_LOG(@"==============================================");
        SC_LOG(@" sy can clone %s (bootstrap)", SC_VERSION);
        SC_LOG(@" bundle=%@", [[NSBundle mainBundle] bundleIdentifier]);
        SC_LOG(@"==============================================");

        [SCConfig shared];

        /* 1) 运行时 hook —— 必须最早 */
        [[SCHookInstaller shared] install];

        /* 2) 授权：本地放行，卡密后台可选 */
        [[SCLicense shared] startWithCompletion:^(BOOL ok) {
            SC_LOG(@"[BOOT] license=%d (%@)", ok, [SCLicense shared].statusText);
        }];

        /* 3) 管线 */
        [[SCPipeline shared] start];

        /* 4) 悬浮面板 —— 等 App 启动完成后挂 */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [[SCPanel shared] installIfNeeded];
        });

        /* 5) 回到前台时刷新配置（支持热切换） */
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            [[SCPipeline shared] reloadConfig];
        }];
    }
}
