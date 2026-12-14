#import "SCCommon.h"

@class SCFrameStore;

@protocol SCFrameReader <NSObject>
- (void)frameStoreDidUpdatePresentationTime:(CMTime)pts;
@end

/* 帧仓库：
 * - 解码线程调 updatePixelBuffer:presentationTime: 写入最新源帧
 * - 相机回调线程调 copyCurrentPixelBuffer 取帧，再 paintIntoSampleBuffer: 原地改写
 */
@interface SCFrameStore : NSObject <SCFrameReader>

@property (nonatomic, assign) NSInteger rotation;   /* 0/90/180/270 */
@property (nonatomic, assign) BOOL mirrored;
@property (nonatomic, assign, readonly) long long injectHits;
@property (nonatomic, assign, readonly) long long injectFails;
@property (nonatomic, assign) CMTime pts;

+ (instancetype)shared;

- (void)updatePixelBuffer:(CVPixelBufferRef)src presentationTime:(CMTime)pts;
- (CVPixelBufferRef)copyCurrentPixelBuffer CF_RETURNS_RETAINED;
- (BOOL)hasFrame;

/* 把源帧画进相机 CMSampleBuffer（原地改写其 CVPixelBuffer） */
- (BOOL)paintIntoSampleBuffer:(CMSampleBufferRef)sampleBuffer;

/* 预览取图 */
- (UIImage *)copyPreviewImage;
- (CGFloat)previewAspect;

- (void)addFrameReader:(id<SCFrameReader>)reader;
- (void)removeFrameReader:(id<SCFrameReader>)reader;

@end
