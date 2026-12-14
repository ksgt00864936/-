#import "SCPreviewHijack.h"
#import "SCCommon.h"
#import "SCFrameStore.h"
#import "SCPipeline.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>

/* 每个被找到的预览层，挂一个同尺寸的子图层作为"幕布" */
static NSMutableArray<CALayer *> *gOverlays;
static id<SCFrameReader> gReader;
static NSTimer *gTimer;

#pragma mark - 工具

static NSArray<UIWindow *> *SCAppWindows(void) {
    NSMutableArray<UIWindow *> *out = [NSMutableArray array];
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (w.hidden || w.alpha < 0.01) continue;
            [out addObject:w];
        }
    }
    if (!out.count) [out addObjectsFromArray:[UIApplication sharedApplication].windows];
    return out;
}

static void SCCollectPreviewLayers(CALayer *layer, NSMutableArray<CALayer *> *out) {
    if (!layer) return;
    if ([layer isKindOfClass:NSClassFromString(@"AVCaptureVideoPreviewLayer")]) {
        [out addObject:layer];
    }
    for (CALayer *child in layer.sublayers) SCCollectPreviewLayers(child, out);
}

/* 把最新帧铺到所有幕布上 */
static void SCPaintOverlays(void) {
    SCFrameStore *store = [SCFrameStore shared];
    BOOL inject = [SCPipeline shared].shouldInject;
    CVPixelBufferRef pb = (inject && [store hasFrame]) ? [store copyCurrentPixelBuffer] : NULL;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer *ov in gOverlays) {
        CALayer *host = ov.superlayer;
        if (!host) { ov.hidden = YES; continue; }
        ov.frame = host.bounds;
        if (pb) {
            ov.hidden = NO;
            ov.contents = (__bridge id)pb;
        } else {
            ov.hidden = YES;
            ov.contents = nil;
        }
    }
    [CATransaction commit];
    if (pb) CVPixelBufferRelease(pb);
}

#pragma mark - 扫描

static void SCSyncOverlays(void) {
    if (!gOverlays) gOverlays = [NSMutableArray array];

    NSMutableArray<CALayer *> *found = [NSMutableArray array];
    for (UIWindow *w in SCAppWindows()) SCCollectPreviewLayers(w.layer, found);

    /* 给新发现的预览层挂幕布 */
    for (CALayer *preview in found) {
        if (!preview.bounds.size.width || !preview.bounds.size.height) continue;
        BOOL has = NO;
        for (CALayer *ov in gOverlays) {
            if (ov.superlayer == preview) { has = YES; break; }
        }
        if (has) continue;

        CALayer *ov = [CALayer layer];
        ov.frame = preview.bounds;
        ov.contentsGravity = kCAGravityResizeAspectFill;
        ov.masksToBounds = YES;
        ov.hidden = YES;
        ov.backgroundColor = [UIColor blackColor].CGColor;
        ov.name = @"sycan-overlay";
        if (preview.contentsScale > 0) ov.contentsScale = preview.contentsScale;
        [preview addSublayer:ov];
        [gOverlays addObject:ov];
        SC_LOG(@"[PREVIEW] overlay attached to %@ size=%.0fx%.0f",
               NSStringFromClass([preview class]), preview.bounds.size.width, preview.bounds.size.height);
    }

    /* 清掉已经失效的 */
    NSMutableArray *dead = [NSMutableArray array];
    for (CALayer *ov in gOverlays) {
        CALayer *host = ov.superlayer;
        BOOL alive = NO;
        for (CALayer *preview in found) {
            if (host == preview) { alive = YES; break; }
        }
        if (!alive) { [ov removeFromSuperlayer]; [dead addObject:ov]; }
    }
    if (dead.count) [gOverlays removeObjectsInArray:dead];
}

#pragma mark - 帧驱动

@interface SCPreviewReader : NSObject <SCFrameReader>
@end

@implementation SCPreviewReader
- (void)frameStoreDidUpdatePresentationTime:(CMTime)pts {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gOverlays.count) SCPaintOverlays();
    });
}
@end

void SCPreviewHijackStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gOverlays = [NSMutableArray array];
        gReader = (id<SCFrameReader>)[SCPreviewReader new];
        [[SCFrameStore shared] addFrameReader:gReader];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            /* 1 秒扫一次窗口树找预览层（抖音切页面会重建预览层） */
            gTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                     repeats:YES
                                                       block:^(NSTimer *t) {
                SCSyncOverlays();
                SCPaintOverlays();
            }];
            SCSyncOverlays();
            SC_LOG(@"[PREVIEW] hijack started");
        });
    });
}