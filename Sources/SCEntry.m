#import "SCCommon.h"
#import "SCHookInstaller.h"
#import "SCConfig.h"
#import "SCPipeline.h"
#import "SCPanel.h"
#import "SCLicense.h"
#import "SCFrameStore.h"
#import "SCAudioStore.h"
#import "SCPreviewHijack.h"
#import <signal.h>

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

        /* socket 对端断开时写数据会触发 SIGPIPE，默认动作是直接杀进程。
         * 这里忽略掉，避免"网络一断 App 就退"的假闪退。 */
        signal(SIGPIPE, SIG_IGN);

        @try { [SCConfig shared]; }
        @catch (NSException *e) { SC_LOG(@"[BOOT] config failed %@", e.reason); }

        /* 1) 运行时 hook —— 必须最早 */
        @try { [[SCHookInstaller shared] install]; }
        @catch (NSException *e) { SC_LOG(@"[BOOT] hook install failed %@", e.reason); }

        /* 2) 授权：本地放行，卡密后台可选 */
        @try {
            [[SCLicense shared] startWithCompletion:^(BOOL ok) {
                SC_LOG(@"[BOOT] license=%d (%@)", ok, [SCLicense shared].statusText);
            }];
        }
        @catch (NSException *e) { SC_LOG(@"[BOOT] license failed %@", e.reason); }

        /* 3) 管线 */
        @try { [[SCPipeline shared] start]; }
        @catch (NSException *e) { SC_LOG(@"[BOOT] pipeline start failed %@", e.reason); }

        /* 4) 协议弹窗：自己滚到底并点掉「同意」，省得手动点 */
        @try { SCAutoAgreeStart(); }
        @catch (NSException *e) { SC_LOG(@"[BOOT] autoagree failed %@", e.reason); }

        /* 4-b) 预览层覆盖（参考版 VCamPreviewHijack 的做法）：
         * 抖音预览走 AVCaptureVideoPreviewLayer 时，光改 sample buffer 是看不到画面的 */
        @try { SCPreviewHijackStart(); }
        @catch (NSException *e) { SC_LOG(@"[BOOT] preview hijack failed %@", e.reason); }

        /* 5) 悬浮面板 —— 等 App 启动完成后挂 */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [[SCPanel shared] installIfNeeded];
        });

        /* 6) 回到前台时刷新配置（支持热切换） */
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            [[SCPipeline shared] reloadConfig];
        }];
    }
}
