#import "SCFrameStore.h"

/* BGRA / 420 平面的旋转与镜像。抖音相机通常是 420f 或 BGRA，两条都要覆盖。 */

static inline void SC_CopyPlane(uint8_t *dst, size_t dstStride,
                               const uint8_t *src, size_t srcStride,
                               size_t w, size_t h) {
    const size_t row = MIN(dstStride, srcStride);
    for (size_t y = 0; y < h; y++) memcpy(dst + y * dstStride, src + y * srcStride, row);
}

@implementation SCFrameStore {
    CVPixelBufferRef _current;      /* 持有的最新源帧 */
    NSLock *_lock;
    NSMutableArray<id<SCFrameReader>> *_readers;
    CIContext *_ciContext;
}

+ (instancetype)shared {
    static SCFrameStore *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [SCFrameStore new];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [NSLock new];
        _readers = [NSMutableArray new];
        _ciContext = [CIContext contextWithOptions:nil];
    }
    return self;
}

- (void)dealloc {
    if (_current) CVPixelBufferRelease(_current);
}

#pragma mark - 帧写入 / 读取

- (void)updatePixelBuffer:(CVPixelBufferRef)src presentationTime:(CMTime)pts {
    if (!src) return;
    CVPixelBufferRef retained = CVPixelBufferRetain(src);

    [_lock lock];
    if (_current) CVPixelBufferRelease(_current);
    _current = retained;
    self.pts = pts;
    NSArray<id<SCFrameReader>> *readers = [_readers copy];
    [_lock unlock];

    for (id<SCFrameReader> r in readers) {
        if ([r respondsToSelector:@selector(frameStoreDidUpdatePresentationTime:)]) {
            [r frameStoreDidUpdatePresentationTime:pts];
        }
    }
}

- (CVPixelBufferRef)copyCurrentPixelBuffer CF_RETURNS_RETAINED {
    [_lock lock];
    CVPixelBufferRef pb = _current;
    if (pb) CVPixelBufferRetain(pb);
    [_lock unlock];
    return pb;
}

- (BOOL)hasFrame {
    [_lock lock];
    BOOL ok = (_current != NULL);
    [_lock unlock];
    return ok;
}

- (void)addFrameReader:(id<SCFrameReader>)reader {
    if (!reader) return;
    [_lock lock];
    if (![_readers containsObject:reader]) [_readers addObject:reader];
    [_lock unlock];
}

- (void)removeFrameReader:(id<SCFrameReader>)reader {
    if (!reader) return;
    [_lock lock];
    [_readers removeObject:reader];
    [_lock unlock];
}

#pragma mark - 注入

- (BOOL)paintIntoSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!sampleBuffer || !CMSampleBufferIsValid(sampleBuffer)) return NO;

    CVPixelBufferRef camera = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!camera) return NO;

    CVPixelBufferRef src = [self copyCurrentPixelBuffer];
    if (!src) return NO;

    const OSType camFmt = CVPixelBufferGetPixelFormatType(camera);
    const OSType srcFmt = CVPixelBufferGetPixelFormatType(src);
    const size_t cw = CVPixelBufferGetWidth(camera), chh = CVPixelBufferGetHeight(camera);
    const size_t sw = CVPixelBufferGetWidth(src), sh = CVPixelBufferGetHeight(src);
    BOOL ok = NO;

    const BOOL needsTransform = (self.rotation != 0) || self.mirrored;
    const BOOL sameGeometry = (cw == sw) && (chh == sh);

    if (!needsTransform && sameGeometry && camFmt == srcFmt) {
        /* 最快路径：逐平面直拷 */
        if (CVPixelBufferIsPlanar(camera)) {
            CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
            CVPixelBufferLockBaseAddress(camera, 0);
            const size_t planes = MIN(CVPixelBufferGetPlaneCount(camera), CVPixelBufferGetPlaneCount(src));
            for (size_t p = 0; p < planes; p++) {
                const size_t pw = CVPixelBufferGetWidthOfPlane(src, p);
                const size_t ph = CVPixelBufferGetHeightOfPlane(src, p);
                const size_t ss = CVPixelBufferGetBytesPerRowOfPlane(src, p);
                const size_t ds = CVPixelBufferGetBytesPerRowOfPlane(camera, p);
                const uint8_t *sp = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, p);
                uint8_t *dp = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(camera, p);
                if (!sp || !dp) continue;
                SC_CopyPlane(dp, ds, sp, ss, MIN(ds, ss), ph);
                (void)pw;
            }
            CVPixelBufferUnlockBaseAddress(camera, 0);
            CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
            ok = YES;
        } else {
            CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
            CVPixelBufferLockBaseAddress(camera, 0);
            const size_t ss = CVPixelBufferGetBytesPerRow(src);
            const size_t ds = CVPixelBufferGetBytesPerRow(camera);
            const uint8_t *sp = (const uint8_t *)CVPixelBufferGetBaseAddress(src);
            uint8_t *dp = (uint8_t *)CVPixelBufferGetBaseAddress(camera);
            if (sp && dp) { SC_CopyPlane(dp, ds, sp, ss, MIN(ds, ss), sh); ok = YES; }
            CVPixelBufferUnlockBaseAddress(camera, 0);
            CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
        }
    } else {
        /* 旋转/镜像/尺寸或格式不一致：统一走 CoreImage，一次渲染完成缩放+旋转+镜像+色域转换 */
        @try {
            CIImage *ci = [CIImage imageWithCVPixelBuffer:src];
            CGAffineTransform t = CGAffineTransformIdentity;
            if (self.mirrored) t = CGAffineTransformScale(t, -1, 1);
            if (self.rotation == 90)  t = CGAffineTransformRotate(t, (CGFloat)M_PI_2);
            if (self.rotation == 180) t = CGAffineTransformRotate(t, (CGFloat)M_PI);
            if (self.rotation == 270) t = CGAffineTransformRotate(t, (CGFloat)(-M_PI_2));
            CIImage *placed = [ci imageByApplyingTransform:t];
            CGRect extent = placed.extent;
            CGFloat sx = (CGFloat)cw / MAX(1.0, extent.size.width);
            CGFloat sy = (CGFloat)chh / MAX(1.0, extent.size.height);
            CGFloat scale = MAX(sx, sy);   /* fill，多余裁掉 */
            placed = [placed imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
            CGRect e2 = placed.extent;
            CGFloat ox = MAX(0, (e2.size.width - (CGFloat)cw) / 2);
            CGFloat oy = MAX(0, (e2.size.height - (CGFloat)chh) / 2);
            placed = [placed imageByCroppingToRect:CGRectMake(e2.origin.x + ox, e2.origin.y + oy,
                                                             (CGFloat)cw, (CGFloat)chh)];
            placed = [placed imageByApplyingTransform:
                      CGAffineTransformMakeTranslation(-placed.extent.origin.x,
                                                       -placed.extent.origin.y)];
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            [_ciContext render:placed toCVPixelBuffer:camera
                        bounds:CGRectMake(0, 0, (CGFloat)cw, (CGFloat)chh)
                   colorSpace:cs];
            CGColorSpaceRelease(cs);
            ok = YES;
        } @catch (NSException *e) {
            SC_LOG(@"[FRAME] CI render exception: %@", e.reason);
            ok = NO;
        }
    }

    CVPixelBufferRelease(src);

    if (ok) {
        _injectHits++;
        self.pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    } else {
        _injectFails++;
    }
    return ok;
}

#pragma mark - 预览

- (UIImage *)copyPreviewImage {
    CVPixelBufferRef src = [self copyCurrentPixelBuffer];
    if (!src) return nil;
    CIImage *ci = [CIImage imageWithCVPixelBuffer:src];
    CGImageRef cg = [_ciContext createCGImage:ci fromRect:ci.extent];
    CVPixelBufferRelease(src);
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}

- (CGFloat)previewAspect {
    CVPixelBufferRef src = [self copyCurrentPixelBuffer];
    if (!src) return 9.0 / 16.0;
    CGFloat a = (CGFloat)CVPixelBufferGetHeight(src) / (CGFloat)MAX(1, CVPixelBufferGetWidth(src));
    CVPixelBufferRelease(src);
    return a;
}

- (void)frameStoreDidUpdatePresentationTime:(CMTime)pts {
    /* 由 SCPreviewHijack 覆写，内部空实现 */
}

@end
