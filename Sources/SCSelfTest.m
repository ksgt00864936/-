#import "SCCommon.h"
#import "SCFrameStore.h"
#import "SCAudioStore.h"
#import "SCPipeline.h"
#import "SCConfig.h"
#import "SCDecoder.h"
#import "SCHookInstaller.h"

/* ==================== 自检 ====================
 * 在 App 内跑一遍关键组件，尽早暴露缺失的符号/权限问题。
 */

static void SCSelfCheck(void) {
    SC_LOG(@"[SELFTEST] ---- start ----");

    /* 1. 帧仓库 */
    SCFrameStore *store = [SCFrameStore shared];
    store.rotation = 90;
    store.mirrored = YES;
    SC_LOG(@"[SELFTEST] frameStore hasFrame=%d", [store hasFrame]);

    /* 2. 音频仓库 */
    SCAudioStore *audio = [SCAudioStore shared];
    [audio setActive:YES];
    SC_LOG(@"[SELFTEST] audioStore rate=%u ch=%u", [audio inSampleRate], [audio inChannels]);

    /* 3. 解码器 */
    SCDecoder *dec = [SCDecoder new];
    SC_LOG(@"[SELFTEST] decoder videoReady=%d audioReady=%d",
           [dec videoReady], [dec audioReady]);

    /* 4. 管线 */
    SCPipeline *p = [SCPipeline shared];
    SC_LOG(@"[SELFTEST] pipeline inject=%d audio=%d status=%@",
           p.shouldInject, p.shouldInjectAudio, [p statusLine]);

    /* 5. hook */
    SC_LOG(@"[SELFTEST] hooks installed=%d", [[SCHookInstaller shared] installed]);

    /* 6. 配置 */
    SCConfig *c = [SCConfig shared];
    SC_LOG(@"[SELFTEST] config enabled=%d transport=%@ url=%@",
           c.enabled, [c transportName], [c pullURL] ?: @"-");

    /* 7. 系统 */
    SC_LOG(@"[SELFTEST] device=%@ system=%@", [[UIDevice currentDevice] model],
           [[UIDevice currentDevice] systemVersion]);
    SC_LOG(@"[SELFTEST] ---- done ----");
}

__attribute__((constructor))
static void SCLaunchSelfCheck(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        /* 只有在设置里打开 SELFTEST 时才跑，避免线上噪音 */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSNumber *v = [[NSUserDefaults standardUserDefaults] objectForKey:@"sycan_selftest"];
            if (v.boolValue) SCSelfCheck();
        });
    });
}
